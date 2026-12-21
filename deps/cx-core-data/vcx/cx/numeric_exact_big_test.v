module cx

// numeric_exact_big_test.v — the differential proof of the long-operand lane
// (numeric_exact_big.v, cx-private#1820 §6 gap-271 and §10 gap-275).
//
// The lane must answer the digit path's bytes exactly: the digit routines
// (cx_exact_*_digits, dg_divmod) are the ORACLE, kept unchanged, and every
// assertion compares the lane's OWN functions (exact_big_add / _sub / _mul,
// dg_divmod_fast) with them, so the test cannot pass because a dispatcher
// stopped reaching the lane. Operands run from one to 120 digits (across the
// eight-digit groups and the nine-digit small-factor bound), with signs, a
// rare leading `+`, redundant leading zeros, scales 0..12, the `1.10` shape
// and zeros. The RNG is seeded, so a failure reproduces; the failing pair is
// printed before the assert fires.

const big_diff_iters = 20_000

struct BigRng {
mut:
	s u64
}

fn (mut r BigRng) next() u64 {
	mut x := r.s
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	r.s = x
	return x
}

fn (mut r BigRng) n(bound int) int {
	return int(r.next() % u64(bound))
}

fn (mut r BigRng) digits(nsig int) string {
	mut b := []u8{cap: nsig}
	b << u8(`1` + r.n(9))
	for _ in 0 .. nsig - 1 {
		// runs of 9s and 0s exercise the carries and borrows across groups
		k := r.n(10)
		b << if k < 3 { u8(`9`) } else if k < 5 { u8(`0`) } else { u8(`0` + r.n(10)) }
	}
	return b.bytestr()
}

fn (mut r BigRng) image() string {
	mut mag := if r.n(100) < 6 { '0'.repeat(1 + r.n(3)) } else { r.digits(1 + r.n(120)) }
	mut scale := if r.n(3) == 0 { 0 } else { r.n(13) }
	if r.n(100) < 10 {
		k := 1 + r.n(3)
		mag += '0'.repeat(k)
		scale += k
	}
	nd := mag.len
	mut ip := ''
	mut fp := ''
	if nd > scale {
		ip = mag[..nd - scale]
		fp = mag[nd - scale..]
	} else {
		ip = '0'
		fp = '0'.repeat(scale - nd) + mag
	}
	mut s := '0'.repeat(r.n(3)) + ip
	if scale > 0 {
		s += '.' + fp
	}
	if r.n(2) == 0 {
		s = '-' + s
	} else if r.n(30) == 0 {
		s = '+' + s
	}
	return s
}

fn test_big_lane_add_sub_mul_match_the_digit_path() {
	mut r := BigRng{
		s: u64(0x9E3779B97F4A7C15)
	}
	for _ in 0 .. big_diff_iters {
		a := r.image()
		b := r.image()
		add := exact_big_add(a, b) or { panic('lane declined ${a} + ${b}') }
		if add != cx_exact_add_digits(a, b) {
			eprintln('add: ${a} + ${b}: lane ${add} oracle ${cx_exact_add_digits(a, b)}')
		}
		assert add == cx_exact_add_digits(a, b)
		sub := exact_big_sub(a, b) or { panic('lane declined ${a} - ${b}') }
		if sub != cx_exact_sub_digits(a, b) {
			eprintln('sub: ${a} - ${b}: lane ${sub} oracle ${cx_exact_sub_digits(a, b)}')
		}
		assert sub == cx_exact_sub_digits(a, b)
		mul := exact_big_mul(a, b) or { panic('lane declined ${a} x ${b}') }
		if mul != cx_exact_mul_digits(a, b) {
			eprintln('mul: ${a} x ${b}: lane ${mul} oracle ${cx_exact_mul_digits(a, b)}')
		}
		assert mul == cx_exact_mul_digits(a, b)
	}
}

fn test_big_lane_divmod_matches_the_digit_path() {
	mut r := BigRng{
		s: u64(0xD1B54A32D192ED03)
	}
	for _ in 0 .. big_diff_iters {
		a := r.digits(1 + r.n(160))
		b := r.digits(1 + r.n(80))
		qf, rf := dg_divmod_fast(a, b)
		qo, ro := dg_divmod(a, b)
		if qf != qo || rf != ro {
			eprintln('divmod: ${a} / ${b}: lane (${qf}, ${rf}) oracle (${qo}, ${ro})')
		}
		assert qf == qo
		assert rf == ro
	}
}

fn test_big_lane_declines_what_it_does_not_model() {
	for img in ['', '-', '.', '1e5', '1.2.3', 'x'] {
		if _ := exact_big_add(img, '1') {
			assert false, 'the lane took ${img}'
		}
	}
}

// cx-core-data#62: the copy-free integral-division and comparison lanes
// answer the digit path's bytes (and ordering) on the same random images.
fn test_big_lane_idiv_mod_cmp_match_the_digit_path() {
	mut r := BigRng{
		s: u64(0x2545F4914F6CDD1D)
	}
	for _ in 0 .. big_diff_iters {
		a := r.image()
		b := r.image()
		c := exact_big_cmp(a, b) or { panic('lane declined ${a} <=> ${b}') }
		if c != cx_exact_num_cmp_digits(a, b) {
			eprintln('cmp: ${a} <=> ${b}: lane ${c} oracle ${cx_exact_num_cmp_digits(a, b)}')
		}
		assert c == cx_exact_num_cmp_digits(a, b)
		oq := cx_exact_idiv_digits(a, b) or {
			// a zero divisor: the lane declines and the digit path refuses
			if _ := exact_big_idiv(a, b) {
				assert false, 'the lane divided ${a} by zero ${b}'
			}
			continue
		}
		q := exact_big_idiv(a, b) or { panic('lane declined ${a} idiv ${b}') }
		if q != oq {
			eprintln('idiv: ${a} / ${b}: lane ${q} oracle ${oq}')
		}
		assert q == oq
		om := cx_exact_mod_digits(a, b) or { panic('oracle refused ${a} mod ${b}') }
		m := exact_big_mod(a, b) or { panic('lane declined ${a} mod ${b}') }
		if m != om {
			eprintln('mod: ${a} % ${b}: lane ${m} oracle ${om}')
		}
		assert m == om
		if oiq, oir := cx_exact_int_divmod_digits(a, b) {
			iq, ir := exact_big_int_divmod(a, b) or { panic('lane declined ${a} divmod ${b}') }
			assert iq == oiq && ir == oir, 'divmod: ${a} / ${b}: lane (${iq}, ${ir}) oracle (${oiq}, ${oir})'
		} else {
			if _, _ := exact_big_int_divmod(a, b) {
				assert false, 'the lane took a scaled divmod ${a} / ${b}'
			}
		}
	}
	// the ordering's edge shapes: zeros of any sign and scale, trailing zeros
	for pair in [['0', '-0.00'], ['1.10', '1.1'], ['-0', '0'], ['007', '7.000'], ['0.001', '0.0010'],
		['-1.5', '-1.50001'], ['+9', '10'], ['99999999', '100000000']] {
		assert exact_big_cmp(pair[0], pair[1]) or { 99 } == cx_exact_num_cmp_digits(pair[0], pair[1]), '${pair}'
		assert exact_big_cmp(pair[1], pair[0]) or { 99 } == cx_exact_num_cmp_digits(pair[1], pair[0]), '${pair}'
	}
}

// cx-core-data#62 slice 2: bigints held as their limbs answer the image
// lane's bytes for + - x idiv mod and its ordering, render the same image
// through every accessor, and compare equal to the image-held scalar.
fn test_big_limbs_match_the_image_lane() {
	mut r := BigRng{
		s: u64(0x6A09E667F3BCC909)
	}
	for _ in 0 .. big_diff_iters {
		mut ia := if r.n(100) < 6 { '0' } else { r.digits(1 + r.n(120)) }
		mut ib := if r.n(100) < 6 { '0' } else { r.digits(1 + r.n(60)) }
		if r.n(2) == 0 && ia != '0' {
			ia = '-' + ia
		}
		if r.n(2) == 0 && ib != '0' {
			ib = '-' + ib
		}
		a := big_from_image(ia) or { panic('declined ${ia}') }
		b := big_from_image(ib) or { panic('declined ${ib}') }
		assert big_image(a) == ia
		assert big_image(big_add(a, b)) == cx_exact_add_digits(ia, ib), '${ia} + ${ib}'
		assert big_image(big_sub(a, b)) == cx_exact_sub_digits(ia, ib), '${ia} - ${ib}'
		assert big_image(big_mul(a, b)) == cx_exact_mul_digits(ia, ib), '${ia} x ${ib}'
		assert big_cmp(a, b) == cx_exact_num_cmp_digits(ia, ib), '${ia} <=> ${ib}'
		if ib != '0' {
			q := big_idiv(a, b) or { panic('idiv declined') }
			assert big_image(q) == cx_exact_idiv_digits(ia, ib) or { '?' }, '${ia} idiv ${ib}'
			m := big_mod(a, b) or { panic('mod declined') }
			assert big_image(m) == cx_exact_mod_digits(ia, ib) or { '?' }, '${ia} mod ${ib}'
		} else {
			if _ := big_idiv(a, b) {
				assert false, 'idiv by zero answered'
			}
		}
		// the node carries the limbs and answers the image everywhere
		n := mk_bigint(a)
		assert n.flags & node_flag_big != 0
		assert n.string_value() == ia
		assert n.scalar_value().string_value() == ia
		held := n.scalar_node().value.big_limbs() or { panic('the node lost its limbs') }
		assert held.limbs == a.limbs
		img_node := mk_scalar(.bigint_type, sv_string(ia.clone()))
		assert n == img_node
		read := cx_exact_int_limbs(img_node.scalar_node()) or { panic('the image did not read') }
		assert read.limbs == a.limbs
	}
	for v in [i64(0), 1, -1, 99999999, 100000000, -100000000, 9223372036854775807,
		-9223372036854775807 - 1] {
		b := big_from_i64(v)
		assert big_image(b) == v.str()
		back := big_to_i64(b) or { panic('${v} did not fit') }
		assert back == v
	}
	over := big_from_image('9223372036854775808') or { panic('declined') }
	if _ := big_to_i64(over) {
		assert false, 'over i64 answered'
	}
	if _ := big_from_image('1.5') {
		assert false, 'a scaled image read as an integer'
	}
}

// cx-core-data#64: the short division (a quotient under 10^8 estimated from
// the top limbs in floating point, then settled) and the decoupled
// small-multiply answer what the digit path answers — on quotients at the
// edges (0, 1, 9, 10^8 - 1), divisors with all-nines / all-zero limbs (where a
// truncated estimate is furthest off) and remainders 0 and v - 1.
fn test_short_division_and_small_multiply_match_the_digit_path() {
	mut r := BigRng{
		s: u64(0x9E3779B97F4A7C15)
	}
	for it in 0 .. big_diff_iters / 4 {
		nl := 2 + r.n(30)
		mut vd := []u8{}
		match it % 4 {
			0 { vd = '9'.repeat(nl * 8).bytes() }
			1 { vd = ('1' + '0'.repeat(nl * 8 - 1)).bytes() }
			2 { vd = ('99999999' + '0'.repeat(nl * 8 - 8)).bytes() }
			else { vd = r.digits(nl * 8 - r.n(7)).bytes() }
		}
		v := vd.bytestr()
		q := match r.n(6) {
			0 { '0' }
			1 { '1' }
			2 { '9' }
			3 { '99999999' }
			4 { '99999998' }
			else { r.digits(1 + r.n(8)) }
		}
		rem := match r.n(3) {
			0 { '0' }
			1 { cx_exact_sub_digits(v, '1') }
			else { cx_exact_idiv_digits(r.digits(1 + r.n(nl * 8)), v) or { '0' } }
		}
		rem_ok := if cx_exact_num_cmp_digits(rem, v) < 0 { rem } else { '0' }
		u := cx_exact_add_digits(cx_exact_mul_digits(q, v), rem_ok)
		lq, lr := lb_divmod(lb_of_digits(u), lb_of_digits(v))
		assert lb_str(lq) == q, '${u} / ${v}: quotient ${lb_str(lq)} want ${q}'
		assert lb_str(lr) == rem_ok, '${u} % ${v}: remainder ${lb_str(lr)} want ${rem_ok}'
		qo, _ := lb_divmod_opt(lb_of_digits(u), lb_of_digits(v), false)
		assert lb_str(qo) == q
		m := u64(r.n(100000000))
		assert lb_str(lb_trimmed(lb_mul_small(lb_of_digits(v), m))) == cx_exact_mul_digits(v, m.str())
	}
}

fn lb_trimmed(x []u32) []u32 {
	mut y := x.clone()
	lb_trim(mut y)
	return y
}

// cx-core-data#69: the owned operations answer big_add / big_sub / big_mul's
// values for every ownership of the two operands; an operand not owned is
// never written; an answer built in an owned operand's buffer stays right
// when the next owned step reuses it (the spigot's chain), and `x - 0` /
// `0 + x` over an unowned x answer a fresh record, never x's.
fn big_owned_fresh(img string) &BigLimbs {
	b := big_from_image(img) or { panic('declined ${img}') }
	return big_copy(b, false)
}

fn test_owned_operations_match_the_shared_ones() {
	mut r := BigRng{
		s: u64(0x3C6EF372FE94F82B)
	}
	for _ in 0 .. big_diff_iters {
		mut ia := if r.n(100) < 6 { '0' } else { r.digits(1 + r.n(90)) }
		mut ib := if r.n(100) < 6 { '0' } else if r.n(4) == 0 { r.digits(1 + r.n(8)) } else { r.digits(1 + r.n(90)) }
		if r.n(2) == 0 && ia != '0' {
			ia = '-' + ia
		}
		if r.n(2) == 0 && ib != '0' {
			ib = '-' + ib
		}
		want_add := cx_exact_add_digits(ia, ib)
		want_sub := cx_exact_sub_digits(ia, ib)
		want_mul := cx_exact_mul_digits(ia, ib)
		for own in 0 .. 4 {
			oa := own & 1 != 0
			ob := own & 2 != 0
			for op in 0 .. 3 {
				a := big_owned_fresh(ia)
				b := big_owned_fresh(ib)
				got := match op {
					0 { big_addsub_owned(a, oa, b, ob, false) }
					1 { big_addsub_owned(a, oa, b, ob, true) }
					else { big_mul_owned(a, oa, b, ob) }
				}
				want := match op {
					0 { want_add }
					1 { want_sub }
					else { want_mul }
				}
				assert big_image(got) == want, '${ia} op${op} ${ib} own=${own}'
				if !oa {
					assert big_image(a) == ia, 'unowned a written: ${ia} op${op} ${ib}'
					assert voidptr(got) != voidptr(a), 'answer aliases unowned a'
				}
				if !ob {
					assert big_image(b) == ib, 'unowned b written: ${ia} op${op} ${ib}'
					assert voidptr(got) != voidptr(b), 'answer aliases unowned b'
				}
				// the chain: the answer, owned, takes the next step in place
				m := i64(r.n(99999999)) - 49999999
				chained := big_mul_i64_owned(got, true, m)
				assert big_image(chained) == cx_exact_mul_digits(want, m.str()), '(${want}) x ${m}'
			}
		}
		// a multiplier past one limb, and i64's edges
		for m in [i64(0), 1, -1, 99999999, -99999999, 100000000, -100000000, 9223372036854775807,
			-9223372036854775807 - 1] {
			a := big_owned_fresh(ia)
			assert big_image(big_mul_i64_owned(a, false, m)) == cx_exact_mul_digits(ia, m.str())
			assert big_image(a) == ia
			assert big_image(big_mul_i64_owned(big_owned_fresh(ia), true, m)) == cx_exact_mul_digits(ia,
				m.str())
		}
	}
	// x - 0 never answers x's record (an answer is owned by its caller)
	x := big_owned_fresh('123456789012345678901234567890')
	z := big_from_i64(0)
	assert voidptr(big_sub(x, z)) != voidptr(x)
	assert voidptr(big_addsub_owned(x, false, z, false, true)) != voidptr(x)
	assert voidptr(big_addsub_owned(z, false, x, false, false)) != voidptr(x)
	// a released buffer leaves an empty record
	t := big_owned_fresh('98765432109876543210')
	big_release(t)
	assert t.limbs.len == 0
}

// cx-private#2052 (pi-digits' peak): a dead owned operand's limb buffer
// (big_release: the `[+ [* 3 $num] $acc]` its `[$idiv … $den]` consumed, a
// `$den` grown past its buffer) serves the next fresh answer it fits. An
// explicit free took the bytes out of the collector's pacing count but left
// the span in use until a sweep, and a spigot that frees what it allocates
// never paced one: box-2 p52b 11-26 read 1,448 carves of 5 pages in ONE cycle
// (~58 MB, pool 59,952 KB after it), 70 MB peak at 10,000 digits vs Go 11 MB.
// A fresh answer of 6,000 limbs (47 KB, past the small classes) built 3,000
// times, each released, takes at most four buffers.
fn test_a_released_buffer_serves_the_next_fresh_answer() {
	mut limbs := []u64{len: 6000}
	for k in 0 .. limbs.len {
		limbs[k] = u64(k + 1) * u64(0x9E3779B97F4A7C15)
	}
	limbs[limbs.len - 1] |= u64(1) << 40
	a := big_make(false, limbs)
	assert a.limbs.len == 6000
	mut seen := map[u64]bool{}
	mut x := big_mul_small_owned(a, false, 3, false)
	for k in 0 .. 3000 {
		seen[u64(x.limbs.data)] = true
		want := big_mul(a, big_from_i64(i64(3 + k % 5)))
		assert x.limbs == want.limbs, 'round ${k}'
		big_release(x)
		x = big_mul_small_owned(a, false, u64(3 + (k + 1) % 5), false)
	}
	assert seen.len <= 4, '${seen.len} limb buffers for 3,000 fresh answers of one size (at most 4)'
	// an owned sum built fresh takes the released buffer too, and answers the
	// same limbs as the shared sum
	t := big_mul_small_owned(a, false, 7, false)
	p := u64(t.limbs.data)
	big_release(t)
	s := big_addsub_owned(a, false, a, false, false)
	assert u64(s.limbs.data) == p
	assert s.limbs == big_add(a, a).limbs
}
