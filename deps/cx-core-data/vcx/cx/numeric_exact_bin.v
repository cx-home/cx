module cx

// numeric_exact_bin.v — binary limbs for a bigint held as its value
// (BigLimbs, cx-core-data#62): base 2^64, little-endian u64 limbs, no high
// zero limb (cx-private#2052, pi-digits; 64-bit limbs since cx-private#2051
// lever 4). The decimal lane (BgNum, lb_*) keeps its base-10^8 limbs, parsed
// from and rendered to digit images; a BigLimbs value converts at its edges
// only (bl_of_digits, bl_str), and its arithmetic carries by the word: a
// multiplication by a small factor is one 128-bit product per limb
// (limbs64.h: mul + umulh on arm64), where a base-10^8 limb cost a division
// by 10^8 and a 2^32 limb walked twice the limbs (the spigot's ~350,000
// operations over ~520 limbs at 33,000 bits for 10,000 digits — Go's
// math/big holds 64-bit binary limbs, and pi-digits read 3.5x its time on
// 2^32 limbs). Every function here answers trimmed limbs.

#include "@DIR/limbs64.h"

fn C.cx_bl_mac(a u64, b u64, c u64, d u64, hi &u64) u64

fn C.cx_bl_add3(a u64, b u64, c u64, carry &u64) u64

fn C.cx_bl_sub3(a u64, b u64, c u64, borrow &u64) u64

fn C.cx_bl_divrem(hi u64, lo u64, d u64, rem &u64) u64

fn C.cx_bl_qhat(hi u64, lo u64, vtop u64, vnext u64, un2 u64) u64

fn C.cx_bl_nlz(v u64) int

fn C.cx_bl_mul1(d &u64, x &u64, n i64, m u64) u64

fn C.cx_bl_addn(d &u64, x &u64, y &u64, s i64, l i64) u64

fn C.cx_bl_subn(d &u64, x &u64, y &u64, s i64, l i64) u64

const bl_dec_chunk = u64(10000000000000000000) // 10^19 < 2^64: the chunk of a conversion
const bl_dec_chunk_digits = 19

// bl_trim drops high zero limbs.
fn bl_trim(mut x []u64) {
	for x.len > 0 && x[x.len - 1] == 0 {
		x.delete_last()
	}
}

// bl_cmp orders two trimmed magnitudes.
@[direct_array_access]
fn bl_cmp(a []u64, b []u64) int {
	if a.len != b.len {
		return if a.len < b.len { -1 } else { 1 }
	}
	for k := a.len - 1; k >= 0; k-- {
		if a[k] != b[k] {
			return if a[k] < b[k] { -1 } else { 1 }
		}
	}
	return 0
}

// bl_add — |a| + |b|.
@[direct_array_access]
fn bl_add(a0 []u64, b0 []u64) []u64 {
	a := if a0.len >= b0.len { a0 } else { b0 }
	b := if a0.len >= b0.len { b0 } else { a0 }
	mut out := []u64{len: a.len + 1}
	mut carry := u64(0)
	for k in 0 .. b.len {
		out[k] = C.cx_bl_add3(a[k], b[k], carry, &carry)
	}
	for k in b.len .. a.len {
		out[k] = C.cx_bl_add3(a[k], 0, carry, &carry)
	}
	out[a.len] = carry
	bl_trim(mut out)
	return out
}

// bl_sub — |a| - |b| for |a| >= |b|.
@[direct_array_access]
fn bl_sub(a []u64, b []u64) []u64 {
	mut out := []u64{len: a.len}
	mut borrow := u64(0)
	for k in 0 .. a.len {
		bk := if k < b.len { b[k] } else { u64(0) }
		out[k] = C.cx_bl_sub3(a[k], bk, borrow, &borrow)
	}
	bl_trim(mut out)
	return out
}

// bl_add_to — DST = |x| + |y| in place (DST may be x or y; its cap holds
// the longer plus one).
@[direct_array_access]
fn bl_add_to(mut dst []u64, x []u64, y []u64) {
	xl := x.len
	yl := y.len
	long := if xl >= yl { xl } else { yl }
	short := if xl >= yl { yl } else { xl }
	unsafe {
		dst.len = long + 1
	}
	// the longer operand first: its tail is carried on (limbs64.h's one
	// carry chain, cx-private#2052)
	lx := if xl >= yl { x } else { y }
	sy := if xl >= yl { y } else { x }
	carry := if long == 0 {
		u64(0)
	} else {
		C.cx_bl_addn(unsafe { &u64(dst.data) }, unsafe { &u64(lx.data) }, unsafe { &u64(sy.data) },
			i64(short), i64(long))
	}
	dst[long] = carry
	bl_trim(mut dst)
}

// bl_sub_to — DST = |x| - |y| in place for |x| >= |y| (DST may be x or y).
@[direct_array_access]
fn bl_sub_to(mut dst []u64, x []u64, y []u64) {
	xl := x.len
	yl := y.len
	unsafe {
		dst.len = xl
	}
	if xl > 0 {
		C.cx_bl_subn(unsafe { &u64(dst.data) }, unsafe { &u64(x.data) }, unsafe { &u64(y.data) },
			i64(yl), i64(xl))
	}
	bl_trim(mut dst)
}

// bl_mul — schoolbook product (a 128-bit accumulator holds a limb product,
// a limb and a carry: (2^64 - 1)^2 + 2 (2^64 - 1) = 2^128 - 1).
@[direct_array_access]
fn bl_mul(a []u64, b []u64) []u64 {
	if a.len == 0 || b.len == 0 {
		return []u64{}
	}
	mut res := []u64{len: a.len + b.len}
	for i in 0 .. a.len {
		ai := a[i]
		if ai == 0 {
			continue
		}
		mut carry := u64(0)
		for j in 0 .. b.len {
			res[i + j] = C.cx_bl_mac(ai, b[j], res[i + j], carry, &carry)
		}
		res[i + b.len] = carry
	}
	bl_trim(mut res)
	return res
}

// bl_mul_small_to — DST = |x| × m for any word m, in place (DST may be x;
// its cap holds x.len + 1).
@[direct_array_access]
fn bl_mul_small_to(mut dst []u64, x []u64, m u64) {
	n := x.len
	unsafe {
		dst.len = n
	}
	carry := if n == 0 {
		u64(0)
	} else {
		C.cx_bl_mul1(unsafe { &u64(dst.data) }, unsafe { &u64(x.data) }, i64(n), m)
	}
	if carry != 0 {
		unsafe {
			dst.len = n + 1
		}
		dst[n] = carry
	}
	bl_trim(mut dst)
}

// bl_mul_small — |x| × m for any word m, as a fresh limb array.
fn bl_mul_small(x []u64, m u64) []u64 {
	mut out := []u64{len: x.len + 1}
	bl_mul_small_to(mut out, x, m)
	return out
}

// bl_add_small — X = |x| + v in place for any word v (x's cap holds one more).
@[direct_array_access]
fn bl_add_small(mut x []u64, v u64) {
	mut carry := v
	for k in 0 .. x.len {
		if carry == 0 {
			return
		}
		x[k] = C.cx_bl_add3(x[k], carry, 0, &carry)
	}
	if carry != 0 {
		x << carry
	}
}

// bl_divmod_small — (|x| / d, |x| % d) for any word d >= 1.
@[direct_array_access]
fn bl_divmod_small(x []u64, d u64) ([]u64, u64) {
	mut q := []u64{len: x.len}
	mut rem := u64(0)
	for k := x.len - 1; k >= 0; k-- {
		q[k] = C.cx_bl_divrem(rem, x[k], d, &rem)
	}
	bl_trim(mut q)
	return q, rem
}

// bl_nlz — the leading zero bits of a non-zero limb.
@[inline]
fn bl_nlz(v u64) int {
	return C.cx_bl_nlz(v)
}

// bl_divmod — (|u| / |v|, |u| % |v|) for v != 0: Knuth's algorithm D in
// base 2^64 (TAOCP vol. 2 §4.3.1; the divisor normalised so its top limb
// has its high bit set, each quotient limb estimated from the top two limbs
// of the running dividend and corrected at most twice, then one multiply
// and subtract across the divisor's width and an add-back when the estimate
// was one too large). The remainder is computed only when asked for.
fn bl_divmod(u []u64, v []u64, want_rem bool) ([]u64, []u64) {
	if !want_rem {
		if q := bl_divmod_short(u, v) {
			return q, []u64{}
		}
	}
	return bl_divmod_long(u, v, want_rem)
}

// bl_divmod_short answers |u| / |v| when the quotient fits one limb and can
// be read off the operands' top limbs: pi-digits' [$idiv (3 num + acc) den]
// is one decimal digit over ~520 limbs, twice a term, and algorithm D paid
// two fresh limb arrays and a multiply-subtract pass for it (cx-private#2052;
// the decimal lane's lb_divmod_short is the same read). Each operand keeps
// its top two limbs as a float (the top one non-zero, so with two kept the
// dropped tail is under 2^-64 of the value; an operand of one limb is a
// division by a word, bl_divmod_long's own fast case): two folds, the divide
// — each rounds once, 2^-53 — and the realignment by a power of two is
// exact, so the estimate is within 10^-15 of u / v. It answers only when the
// estimate is further than 10^-12 of itself from an integer on both sides;
// otherwise it declines and the long division answers (a quotient past
// ~2^40 always declines: the float's own spacing is then wider than that
// margin). No remainder: a caller that wants one asks bl_divmod_long.
@[direct_array_access]
fn bl_divmod_short(u []u64, v []u64) ?[]u64 {
	n := v.len
	if n < 2 || u.len < n || u.len > n + 1 {
		return none
	}
	mut ut := 0.0
	for k := u.len - 1; k >= 0 && k >= u.len - 2; k-- {
		ut = ut * 18446744073709551616.0 + f64(u[k])
	}
	mut vt := 0.0
	for k := n - 1; k >= 0 && k >= n - 2; k-- {
		vt = vt * 18446744073709551616.0 + f64(v[k])
	}
	// ut covers limbs [u.len-2 ..], vt covers [n-2 ..]
	ue := u.len - 2
	ve := n - 2
	mut est := ut / vt
	for _ in 0 .. ue - ve {
		est *= 18446744073709551616.0
	}
	if est != est || est >= 18446744073709551615.0 {
		return none
	}
	q := u64(est)
	frac := est - f64(q)
	tol := est * 1e-12
	if frac <= tol || 1.0 - frac <= tol {
		return none
	}
	mut qq := []u64{}
	if q > 0 {
		qq << q
	}
	return qq
}

// bl_divmod_long — algorithm D, whatever the quotient's width.
@[direct_array_access]
fn bl_divmod_long(u []u64, v []u64, want_rem bool) ([]u64, []u64) {
	if bl_cmp(u, v) < 0 {
		if !want_rem {
			return []u64{}, []u64{}
		}
		return []u64{}, u.clone()
	}
	if v.len == 1 {
		q, r := bl_divmod_small(u, v[0])
		mut rr := []u64{}
		if r > 0 {
			rr << r
		}
		return q, rr
	}
	n := v.len
	m := u.len - n
	s := bl_nlz(v[n - 1])
	// the normalised divisor and dividend (the dividend one limb longer)
	mut vn := []u64{len: n}
	mut un := []u64{len: u.len + 1}
	if s == 0 {
		// a shift by 64 is not a shift: the plain copies
		for i in 0 .. u.len {
			un[i] = u[i]
		}
		un[u.len] = 0
		for i in 0 .. n {
			vn[i] = v[i]
		}
	} else {
		for i := n - 1; i > 0; i-- {
			vn[i] = (v[i] << s) | (v[i - 1] >> (64 - s))
		}
		vn[0] = v[0] << s
		un[u.len] = u[u.len - 1] >> (64 - s)
		for i := u.len - 1; i > 0; i-- {
			un[i] = (u[i] << s) | (u[i - 1] >> (64 - s))
		}
		un[0] = u[0] << s
	}
	vtop := vn[n - 1]
	vnext := vn[n - 2]
	mut q := []u64{len: m + 1}
	for j := m; j >= 0; j-- {
		mut qhat := C.cx_bl_qhat(un[j + n], un[j + n - 1], vtop, vnext, un[j + n - 2])
		// un[j .. j+n] -= qhat × vn
		mut borrow := u64(0)
		mut carry := u64(0)
		for i in 0 .. n {
			p := C.cx_bl_mac(qhat, vn[i], carry, 0, &carry)
			un[i + j] = C.cx_bl_sub3(un[i + j], p, borrow, &borrow)
		}
		un[j + n] = C.cx_bl_sub3(un[j + n], carry, borrow, &borrow)
		if borrow != 0 {
			// qhat was one too large: add the divisor back once
			qhat--
			mut c := u64(0)
			for i in 0 .. n {
				un[i + j] = C.cx_bl_add3(un[i + j], vn[i], c, &c)
			}
			un[j + n] = un[j + n] + c
		}
		q[j] = qhat
	}
	bl_trim(mut q)
	if !want_rem {
		return q, []u64{}
	}
	// the remainder: un[0 .. n] shifted back
	mut r := []u64{len: n}
	if s == 0 {
		for i in 0 .. n {
			r[i] = un[i]
		}
	} else {
		for i in 0 .. n {
			r[i] = (un[i] >> s) | (un[i + 1] << (64 - s))
		}
	}
	bl_trim(mut r)
	return q, r
}

// bl_of — a decimal magnitude (BgNum, no fraction) as binary limbs:
// nineteen digits at a time, each chunk multiplied in and added.
fn bl_of(a BgNum) []u64 {
	mut out := []u64{cap: a.len() / bl_dec_chunk_digits + 2}
	mut i := a.start
	// the first chunk takes the digits that do not fill a nineteen-digit group
	first := (a.end - a.start) % bl_dec_chunk_digits
	if first > 0 {
		mut v := u64(0)
		for k in i .. i + first {
			v = v * 10 + u64(a.digits[k] - `0`)
		}
		bl_add_small(mut out, v)
		i += first
	}
	for i + bl_dec_chunk_digits <= a.end {
		mut v := u64(0)
		for k in i .. i + bl_dec_chunk_digits {
			v = v * 10 + u64(a.digits[k] - `0`)
		}
		bl_mul_small_to(mut out, out, bl_dec_chunk)
		bl_add_small(mut out, v)
		i += bl_dec_chunk_digits
	}
	bl_trim(mut out)
	return out
}

fn bl_of_digits(s string) []u64 {
	n := bg_read(s) or { return []u64{} }
	return bl_of(n)
}

// bl_str — binary limbs as decimal digits without leading zeros ('0' for
// zero): repeated division by 10^19, the remainders the groups from the low
// end.
fn bl_str(x []u64) string {
	if x.len == 0 {
		return '0'
	}
	mut groups := []u64{cap: x.len * 64 / 63 + 2}
	mut cur := x.clone()
	for cur.len > 0 {
		q, r := bl_divmod_small(cur, bl_dec_chunk)
		groups << r
		cur = unsafe { q }
	}
	mut b := []u8{cap: groups.len * bl_dec_chunk_digits}
	top := groups[groups.len - 1].str()
	b << top.bytes()
	for k := groups.len - 2; k >= 0; k-- {
		g := groups[k].str()
		for _ in 0 .. bl_dec_chunk_digits - g.len {
			b << `0`
		}
		b << g.bytes()
	}
	return b.bytestr()
}
