module cx

// pvec_test.v — the persistent vector behind an updated array (cxdm.md §2.5a;
// cx-core-data#44, cx-private#1836 (a)): every size across the tail and root
// boundaries reads back what was written, a set or push never changes the
// vector it was applied to, and a vector-backed array reads through
// Node.element() as the flat array it is.

fn pv_ints(n int) []Node {
	mut out := []Node{cap: n}
	for i in 0 .. n {
		out << mk_int(i64(i))
	}
	return out
}

fn pv_int_at(v &PVec, i int) i64 {
	return v.get(i).scalar_value().int_value()
}

fn test_from_and_push_agree_at_every_boundary() {
	for n in [0, 1, 31, 32, 33, 63, 64, 65, 1023, 1024, 1025, 1055, 1056, 1057, 1088, 33825, 33826] {
		a := pvec_from(pv_ints(n))
		assert a.len() == n
		mut b := pvec_from([]Node{})
		for i in 0 .. n {
			b = b.push(mk_int(i64(i)))
		}
		assert b.len() == n
		for i in 0 .. n {
			assert pv_int_at(a, i) == i64(i), 'from n=${n} i=${i}'
			assert pv_int_at(b, i) == i64(i), 'push n=${n} i=${i}'
		}
		fa := a.to_slice()
		fb := b.to_slice()
		assert fa.len == n && fb.len == n
		for i in 0 .. n {
			assert fa[i].scalar_value().int_value() == i64(i)
			assert fb[i].scalar_value().int_value() == i64(i)
		}
	}
}

fn test_set_copies_the_path_and_keeps_the_operand() {
	for n in [1, 32, 33, 100, 1057, 40000] {
		a := pvec_from(pv_ints(n))
		mut b := a
		for i := 0; i < n; i += 7 {
			b = b.set(i, mk_int(-1))
		}
		for i in 0 .. n {
			assert pv_int_at(a, i) == i64(i), 'operand n=${n} i=${i}'
			want := if i % 7 == 0 { i64(-1) } else { i64(i) }
			assert pv_int_at(b, i) == want, 'result n=${n} i=${i}'
		}
		// a push after a set, and a set after a push, on one shared base
		c := b.push(mk_int(7))
		d := a.push(mk_int(8)).set(0, mk_int(9))
		assert c.len() == n + 1 && d.len() == n + 1
		assert pv_int_at(c, n) == 7 && pv_int_at(d, n) == 8 && pv_int_at(d, 0) == 9
		assert pv_int_at(a, 0) == 0 && a.len() == n
	}
}

fn test_a_vector_backed_array_reads_as_its_flat_twin() {
	n := mk_pvec_array('__cx_arr__', pvec_from(pv_ints(100)).set(5, mk_text('x')), 0)
	vec := n.array_pvec() or { panic('no vector') }
	assert vec.len() == 100
	assert n.element_head().items.len == 0
	el := n.element()
	assert el.name == '__cx_arr__'
	assert el.items.len == 100
	assert el.items[5].text_node().value == 'x'
	assert el.items[99].scalar_value().int_value() == 99
	// the twin is built once and kept; the operations still read the vector
	assert voidptr(n.element()) == voidptr(el)
	v2 := n.array_pvec() or { panic('a twinned array keeps its vector') }
	assert v2.len() == 100
}

fn test_a_copied_element_never_reads_another_payloads_vector() {
	n := mk_pvec_array('__cx_arr__', pvec_from(pv_ints(40)), 0)
	mut copy := *n.element_head() // the meta (and its box) shared, items empty
	m := mk_element(copy)
	if _ := m.array_pvec() {
		assert false, 'the box names its own payload only'
	}
	assert m.element().items.len == 0
}

// ── slice 2: pop, take, drop, concat (RRB) against a flat model ──────────────

struct PvLcg {
mut:
	s u64
}

fn (mut r PvLcg) next(n int) int {
	r.s = r.s * 6364136223846793005 + 1442695040888963407
	return int((r.s >> 33) % u64(n))
}

fn pv_check(v &PVec, model []i64, what string) {
	assert v.len() == model.len, '${what}: len ${v.len()} != ${model.len}'
	assert v.head >= 0 && v.head < pvec_width, '${what}: head ${v.head}'
	assert v.head == 0 || v.len() > v.tail.len, '${what}: head ${v.head} over an empty tree'
	assert pvec_count(v.root, v.shift) - v.head + v.tail.len == model.len, '${what}: tree count'
	assert pv_shape(v.root, v.shift, what) - v.head + v.tail.len == model.len, '${what}: walked count'
	flat := v.to_slice()
	assert flat.len == model.len, '${what}: to_slice len'
	for i, want in model {
		assert v.get(i).scalar_value().int_value() == want, '${what}: get ${i}'
		assert flat[i].scalar_value().int_value() == want, '${what}: flat ${i}'
	}
}

// pv_shape walks every node and answers its item count, asserting each node's
// shape agrees with what it holds: a relaxed node's size table is the
// cumulative count of its children, a strict node's children but the last are
// full (cx-core-data#67: drop and take build size tables without walking).
fn pv_shape(node &PVNode, shift int, what string) int {
	if shift == 0 {
		return node.vals.len
	}
	mut acc := 0
	for i, kid in node.kids {
		c := pv_shape(kid, shift - pvec_bits, what)
		acc += c
		if node.sizes.len > 0 {
			assert node.sizes[i] == acc, '${what}: size table at shift ${shift} slot ${i}'
		} else if i < node.kids.len - 1 {
			assert c == 1 << shift, '${what}: strict child ${i} at shift ${shift} holds ${c}'
		}
	}
	if node.sizes.len > 0 {
		assert node.sizes.len == node.kids.len, '${what}: size table length'
	}
	return acc
}

fn pv_from_model(m []i64) &PVec {
	mut items := []Node{cap: m.len}
	for x in m {
		items << mk_int(x)
	}
	return pvec_from(items)
}

fn test_take_drop_pop_concat_agree_with_a_flat_model() {
	mut r := PvLcg{
		s: 44
	}
	mut next_val := i64(1000000)
	mut vecs := []&PVec{}
	mut models := [][]i64{}
	for n in [0, 1, 5, 31, 32, 33, 64, 100, 1000, 1056, 1057, 5000] {
		mut m := []i64{}
		for i in 0 .. n {
			m << i64(i)
		}
		vecs << pv_from_model(m)
		models << m
	}
	for step in 0 .. 1500 {
		a := r.next(vecs.len)
		va := vecs[a]
		ma := models[a]
		op := r.next(6)
		mut nv := va
		mut nm := ma.clone()
		match op {
			0 {
				nv = va.push(mk_int(next_val))
				nm << next_val
				next_val++
			}
			1 {
				nv = va.pop()
				if nm.len > 0 {
					nm = nm[..nm.len - 1].clone()
				}
			}
			2 {
				k := r.next(ma.len + 1)
				nv = va.take(k)
				nm = ma[..k].clone()
			}
			3 {
				k := r.next(ma.len + 1)
				nv = va.drop(k)
				nm = ma[k..].clone()
			}
			4 {
				b := r.next(vecs.len)
				nv = va.concat(vecs[b])
				nm << models[b]
			}
			else {
				if ma.len > 0 {
					i := r.next(ma.len)
					nv = va.set(i, mk_int(next_val))
					nm[i] = next_val
					next_val++
				}
			}
		}
		pv_check(nv, nm, 'step ${step} op ${op}')
		pv_check(va, ma, 'step ${step} operand')
		if nm.len < 40000 {
			vecs << nv
			models << nm
		}
	}
}

// Repeated concatenation of short vectors keeps the tree shallow — the RRB
// redistribution bounds the extra search steps, so the height tracks log32 n.
fn test_concatenation_keeps_the_tree_shallow() {
	mut r := PvLcg{
		s: 7
	}
	mut v := pvec_from([]Node{})
	mut model := []i64{}
	mut next := i64(0)
	for _ in 0 .. 3000 {
		k := r.next(70)
		mut items := []Node{cap: k}
		for _ in 0 .. k {
			items << mk_int(next)
			model << next
			next++
		}
		v = v.concat(pvec_from(items))
	}
	pv_check(v, model, 'concat chain')
	// log32(~100,000) < 4 levels; RRB allows a small constant more
	assert v.shift <= 6 * pvec_bits, 'height ${v.shift / pvec_bits} levels for ${v.len()} items'
}

// slice 3: updates under a transient token answer what the persistent ones
// answer, write in place only the nodes the token owns, and never touch the
// vector the fold started from (nor one a persistent update made from it).
fn test_transient_updates_agree_and_spare_the_seed() {
	mut r := PvLcg{
		s: 3
	}
	for n in [0, 5, 32, 40, 1100] {
		seed := pv_from_model([]i64{len: n, init: i64(index)})
		mut seed_model := []i64{len: n, init: i64(index)}
		sharer := if n > 0 { seed.set(0, mk_int(-5)) } else { seed } // shares all but one path
		tok := voidptr(&r)
		mut v := seed
		mut model := seed_model.clone()
		for step in 0 .. 3000 {
			if r.next(2) == 0 && model.len > 0 {
				i := r.next(model.len)
				v = v.set_owned(tok, i, mk_int(i64(step)))
				model[i] = i64(step)
			} else {
				v = v.push_owned(tok, mk_int(i64(step)))
				model << i64(step)
			}
		}
		pv_check(v, model, 'transient n=${n}')
		pv_check(seed, seed_model, 'seed n=${n}')
		if n > 0 {
			seed_model[0] = -5
			pv_check(sharer, seed_model, 'sharer n=${n}')
		}
		// the answer is an ordinary persistent vector afterwards
		w := v.set(0, mk_int(77))
		assert v.get(0).scalar_value().int_value() == model[0]
		assert w.get(0).scalar_value().int_value() == 77
	}
}

// cx-core-data#67: repeated drop and take over deep strict and relaxed trees
// (three internal levels) keep every size table equal to what it holds.
fn test_drop_take_over_deep_trees_keep_their_size_tables() {
	mut r := PvLcg{
		s: 67
	}
	mut strict_m := []i64{}
	for i in 0 .. 40000 {
		strict_m << i64(i)
	}
	mut relaxed := pv_from_model([]i64{})
	mut relaxed_m := []i64{}
	for p in 0 .. 60 {
		mut piece := []i64{}
		for i in 0 .. 37 + p * 23 {
			piece << i64(p * 100000 + i)
		}
		relaxed = relaxed.concat(pv_from_model(piece))
		relaxed_m << piece
	}
	for start in [pv_from_model(strict_m), relaxed] {
		base_m := if start.len() == strict_m.len { strict_m } else { relaxed_m }
		mut v := start
		mut m := base_m.clone()
		for step in 0 .. 400 {
			if m.len == 0 {
				break
			}
			if step % 3 == 2 {
				k := m.len - 1 - r.next(if m.len > 40 { 40 } else { m.len })
				v = v.take(k)
				m = m[..k].clone()
			} else {
				k := 1 + r.next(if m.len > 50 { 50 } else { m.len })
				v = v.drop(k)
				m = m[k..].clone()
			}
			if step % 41 == 0 || m.len < 64 {
				pv_check(v, m, 'deep step ${step}')
			}
		}
		pv_check(v, m, 'deep end')
	}
}

// cx-core-data#67: a short drop moves `head` and shares the tree; every
// operation after it — get, set, push, pop, take, drop, concat and the
// transient set/push — answers the model's items.
fn test_head_offset_after_a_short_drop_agrees_with_every_operation() {
	mut m := []i64{}
	for i in 0 .. 3000 {
		m << i64(i)
	}
	v0 := pv_from_model(m)
	for k in [1, 5, 31, 32, 33, 63, 64, 100] {
		v := v0.drop(k)
		mk := m[k..].clone()
		pv_check(v, mk, 'drop ${k}')
		if k < 32 {
			assert v.root == v0.root, 'drop ${k} shares the tree'
			assert v.head == k
		}
		// a second short drop moves head on, or past the first leaf
		v2 := v.drop(7)
		pv_check(v2, mk[7..], 'drop ${k}+7')
		mut ms := mk.clone()
		ms[0] = -1
		ms[1000] = -2
		pv_check(v.set(0, mk_int(-1)).set(1000, mk_int(-2)), ms, 'drop ${k} set')
		mut mp := mk.clone()
		mut vp := v
		for j in 0 .. 70 {
			vp = vp.push(mk_int(i64(-10 - j)))
			mp << i64(-10 - j)
		}
		pv_check(vp, mp, 'drop ${k} push')
		mut mo := mk.clone()
		mut vo := v
		for _ in 0 .. 140 {
			vo = vo.pop()
			mo = mo[..mo.len - 1].clone()
		}
		pv_check(vo, mo, 'drop ${k} pop')
		for n in [1, 17, 32, 500, mk.len - 40, mk.len - 1] {
			pv_check(v.take(n), mk[..n], 'drop ${k} take ${n}')
		}
		pv_check(v.concat(v0.drop(3)), arrays_concat(mk, m[3..]), 'drop ${k} concat')
		pv_check(v0.concat(v), arrays_concat(m, mk), 'concat drop ${k}')
		tok := voidptr(&m)
		mut vt := v
		mut mt := mk.clone()
		for j in 0 .. 40 {
			vt = vt.set_owned(tok, j * 3, mk_int(i64(-100 - j)))
			mt[j * 3] = i64(-100 - j)
			vt = vt.push_owned(tok, mk_int(i64(-200 - j)))
			mt << i64(-200 - j)
		}
		pv_check(vt, mt, 'drop ${k} owned')
		pv_check(v, mk, 'drop ${k} unchanged')
		// a short array: the tree holds one leaf
		w := pv_from_model(m[..40]).drop(k % 9 + 1)
		mw := m[k % 9 + 1..40].clone()
		pv_check(w, mw, 'short drop ${k}')
		mut wo := w
		mut mwo := mw.clone()
		for mwo.len > 0 {
			wo = wo.pop()
			mwo = mwo[..mwo.len - 1].clone()
			pv_check(wo, mwo, 'short drop ${k} pop to ${mwo.len}')
		}
	}
}

fn arrays_concat(a []i64, b []i64) []i64 {
	mut out := a.clone()
	out << b
	return out
}
