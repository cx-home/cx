module cx

// numeric_exact_big.v — the long-operand lane of exact arithmetic
// (cx-private#1820 §6 gap-271, §10 gap-275).
//
// Exact numbers (bigint, decimal) are base-10 images, and the digit path in
// numeric_exact.v works on them ONE DIGIT AT A TIME: an addition or a small
// multiplication pushed each output digit through a growable array (about
// 200 ns per 64-bit word of the value, so walking Fibonacci numbers was 17x the
// same walk over ints), a long multiplication was digit × digit, and long
// division tried each quotient digit by up to nine full multiplications and a
// subtraction, re-concatenating the running remainder — a 1010-place divisor
// cost ~21 ms a division. Images are unchanged; this lane computes the SAME
// answers from them faster:
//
//   - addition, subtraction and a multiplication by a factor of at most nine
//     digits run fused over the digit strings, eight digits per step (an
//     8-byte group parsed at once, the 8-digit result written through a
//     two-digit table);
//   - a longer multiplication and every long division run on base-10^8 limbs
//     (schoolbook multiplication with 64-bit accumulators; Knuth's algorithm D
//     for division), parsed from and rendered back to the digit strings.
//
// The answers are the digit path's, byte for byte: the same sign rule (a zero
// is never negative), the same scales (max(s1, s2) for + and -, s1 + s2 for x),
// the same rendering (exact_render_fast is CxExact.render without its
// quadratic padding loop). The digit path stays the ORACLE (numeric_exact.v),
// and numeric_exact_big_test.v compares this lane with it on random operands.
// An image this lane does not model (anything but an optional sign, digits
// and at most one point with digits around it) is declined, and the digit
// path answers it.

const bg_base = u64(100000000)

const bg_digits2 = '00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899'

// ── image shapes ─────────────────────────────────────────────────────────────

// BgNum — a well-formed image read without copying: sign, the magnitude's
// digits (integer digits then fraction digits, leading zeros skipped) as the
// range [start, end) of `digits`, and the authored scale (fraction length).
struct BgNum {
	neg    bool
	digits string
	start  int
	end    int
	scale  int
}

@[inline]
fn (n BgNum) is_zero() bool {
	return n.start >= n.end
}

@[inline]
fn (n BgNum) len() int {
	return n.end - n.start
}

// bg_read reads an image `[+-]?D*(.D*)?` holding at least one digit. The
// magnitude is the concatenation of its integer and fraction digits; when a
// point is present the digits are copied into one string (the fraction is
// usually short beside the work), otherwise the image itself is the buffer.
fn bg_read(img string) ?BgNum {
	if img.len == 0 {
		return none
	}
	mut i := 0
	mut neg := false
	if img[0] == `-` {
		neg = true
		i = 1
	} else if img[0] == `+` {
		i = 1
	}
	mut dot := -1
	mut ndig := 0
	mut j0 := i
	// The digit run is validated eight bytes at a time (a SWAR test: every
	// byte of the word in '0'..'9' iff neither x - 0x30.. borrows into a
	// byte's high bit nor x + 0x46.. carries into it); the first word holding
	// a point, a sign or any other byte, and the tail, take the byte loop
	// below. A doubling of a long bigint read its image twice a step, byte by
	// byte — this test is most of what gap-271 measured (cx-private#1820 §6).
	$if little_endian {
		for j0 + 8 <= img.len {
			mut x := u64(0)
			unsafe { vmemcpy(&x, &img.str[j0], 8) }
			if ((x - u64(0x3030303030303030)) | (x + u64(0x4646464646464646))) & u64(0x8080808080808080) != 0 {
				break
			}
			ndig += 8
			j0 += 8
		}
	}
	for j in j0 .. img.len {
		c := img[j]
		if c == `.` {
			if dot >= 0 {
				return none
			}
			dot = j
			continue
		}
		if c < `0` || c > `9` {
			return none
		}
		ndig++
	}
	if ndig == 0 {
		return none
	}
	mut digits := img
	mut end := img.len
	mut scale := 0
	if dot >= 0 {
		scale = img.len - dot - 1
		digits = img[i..dot] + img[dot + 1..]
		i = 0
		end = digits.len
	}
	mut start := i
	for start < end && digits[start] == `0` {
		start++
	}
	return BgNum{
		neg:    neg && start < end
		digits: digits
		start:  start
		end:    end
		scale:  scale
	}
}

// exact_render_fast is CxExact.render: the magnitude digits ('0' for zero)
// padded with leading zeros until longer than the scale, the point placed
// `scale` digits from the right, a sign for a negative.
fn exact_render_fast(neg bool, digits string, scale int) string {
	mut d := digits
	if scale == 0 {
		return if neg { '-' + d } else { d }
	}
	if d.len <= scale {
		d = '0'.repeat(scale - d.len + 1) + d
	}
	cut := d.len - scale
	out := d[..cut] + '.' + d[cut..]
	return if neg { '-' + out } else { out }
}

// ── eight digits at a time ───────────────────────────────────────────────────

// bg_parse8 reads the eight ASCII digits at s[i..i+8] as their value.
@[direct_array_access; inline]
fn bg_parse8(s string, i int) u64 {
	$if little_endian {
		mut v := u64(0)
		unsafe { vmemcpy(&v, &s.str[i], 8) }
		v -= u64(0x3030303030303030)
		v = (v * 10) + (v >> 8)
		v = (((v & u64(0x000000FF000000FF)) * u64(0x000F424000000064)) +
			(((v >> 16) & u64(0x000000FF000000FF)) * u64(0x0000271000000001))) >> 32
		return v
	} $else {
		mut v := u64(0)
		for k in 0 .. 8 {
			v = v * 10 + u64(s[i + k] - `0`)
		}
		return v
	}
}

@[direct_array_access; inline]
fn bg_write4(mut buf []u8, p int, v u64) {
	hi := int(v / 100) * 2
	lo := int(v % 100) * 2
	buf[p] = bg_digits2[hi]
	buf[p + 1] = bg_digits2[hi + 1]
	buf[p + 2] = bg_digits2[lo]
	buf[p + 3] = bg_digits2[lo + 1]
}

// bg_swar8 answers the eight ASCII digits of r < 10^8 packed little-endian
// (the leading digit in the low byte), the reverse of bg_parse8: the two
// 4-digit halves in 32-bit lanes (the leading half in the low lane), each split
// by 100 and then each 2-digit lane by 10 with a multiply-shift exact in its
// range (x*5243>>19 = x/100 below 43 699, x*103>>10 = x/10 below 179), the
// lanes never carrying into one another (cx-private#1820 §6, gap-271).
@[inline]
fn bg_swar8(r u64) u64 {
	mut x := (r / 10000) | ((r % 10000) << 32)
	y := ((x * 5243) >> 19) & u64(0x0000007F0000007F)
	x = y | ((x - y * 100) << 16)
	t := ((x * 103) >> 10) & u64(0x000F000F000F000F)
	return (t | ((x - t * 10) << 8)) | u64(0x3030303030303030)
}

// bg_write8 writes r (< 10^8) as eight digits at buf[p..p+8].
@[inline]
fn bg_write8(mut buf []u8, p int, r u64) {
	$if little_endian {
		x := bg_swar8(r)
		unsafe { vmemcpy(&buf[p], &x, 8) }
	} $else {
		bg_write4(mut buf, p, r / 10000)
		bg_write4(mut buf, p + 4, r % 10000)
	}
}

// bg_finish answers buf[pos..] without its leading zeros, '0' when nothing
// is left.
@[direct_array_access]
fn bg_finish(buf []u8, pos_in int) string {
	mut pos := pos_in
	for pos < buf.len - 1 && buf[pos] == `0` {
		pos++
	}
	if pos >= buf.len {
		return '0'
	}
	return buf[pos..].bytestr()
}

// bg_cmp compares two magnitudes.
@[direct_array_access]
fn bg_cmp(a BgNum, b BgNum) int {
	if a.len() != b.len() {
		return if a.len() < b.len() { -1 } else { 1 }
	}
	for k in 0 .. a.len() {
		ca := a.digits[a.start + k]
		cb := b.digits[b.start + k]
		if ca != cb {
			return if ca < cb { -1 } else { 1 }
		}
	}
	return 0
}

// bg_add answers the digits of |a| + |b|.
@[direct_array_access]
fn bg_add(a0 BgNum, b0 BgNum) string {
	a := if a0.len() >= b0.len() { a0 } else { b0 }
	b := if a0.len() >= b0.len() { b0 } else { a0 }
	mut buf := []u8{len: a.len() + 1}
	mut pos := buf.len
	mut i := a.end
	mut j := b.end
	mut carry := u64(0)
	for j - b.start >= 8 {
		x := bg_parse8(a.digits, i - 8) + bg_parse8(b.digits, j - 8) + carry
		carry = if x >= bg_base { u64(1) } else { u64(0) }
		bg_write8(mut buf, pos - 8, x - carry * bg_base)
		pos -= 8
		i -= 8
		j -= 8
	}
	for j > b.start {
		x := u64(a.digits[i - 1] - `0`) + u64(b.digits[j - 1] - `0`) + carry
		carry = if x >= 10 { u64(1) } else { u64(0) }
		buf[pos - 1] = u8(`0` + x - carry * 10)
		pos--
		i--
		j--
	}
	for i - a.start >= 8 {
		x := bg_parse8(a.digits, i - 8) + carry
		carry = if x >= bg_base { u64(1) } else { u64(0) }
		bg_write8(mut buf, pos - 8, x - carry * bg_base)
		pos -= 8
		i -= 8
	}
	for i > a.start {
		x := u64(a.digits[i - 1] - `0`) + carry
		carry = if x >= 10 { u64(1) } else { u64(0) }
		buf[pos - 1] = u8(`0` + x - carry * 10)
		pos--
		i--
	}
	if carry > 0 {
		buf[pos - 1] = `1`
		pos--
	}
	return bg_finish(buf, pos)
}

// bg_sub answers the digits of |a| - |b| for |a| >= |b|.
@[direct_array_access]
fn bg_sub(a BgNum, b BgNum) string {
	mut buf := []u8{len: a.len() + 1}
	mut pos := buf.len
	mut i := a.end
	mut j := b.end
	mut borrow := u64(0)
	for j - b.start >= 8 {
		x := bg_parse8(a.digits, i - 8) + bg_base - bg_parse8(b.digits, j - 8) - borrow
		borrow = if x < bg_base { u64(1) } else { u64(0) }
		bg_write8(mut buf, pos - 8, x + borrow * bg_base - bg_base)
		pos -= 8
		i -= 8
		j -= 8
	}
	for j > b.start {
		x := u64(a.digits[i - 1] - `0`) + 10 - u64(b.digits[j - 1] - `0`) - borrow
		borrow = if x < 10 { u64(1) } else { u64(0) }
		buf[pos - 1] = u8(`0` + x + borrow * 10 - 10)
		pos--
		i--
		j--
	}
	for i - a.start >= 8 {
		x := bg_parse8(a.digits, i - 8) + bg_base - borrow
		borrow = if x < bg_base { u64(1) } else { u64(0) }
		bg_write8(mut buf, pos - 8, x + borrow * bg_base - bg_base)
		pos -= 8
		i -= 8
	}
	for i > a.start {
		x := u64(a.digits[i - 1] - `0`) + 10 - borrow
		borrow = if x < 10 { u64(1) } else { u64(0) }
		buf[pos - 1] = u8(`0` + x + borrow * 10 - 10)
		pos--
		i--
	}
	return bg_finish(buf, pos)
}

// bg_mul_small answers the digits of |a| × m for 1 <= m < 10^9. The digits
// are written from the right into one block that becomes the answer's own
// storage (no zeroed scratch array, no copy into a fresh string: a doubling
// of a long bigint paid both every step, cx-private#1820 §6, gap-271); the
// block is at most nine bytes longer than the answer.
@[direct_array_access]
fn bg_mul_small(a BgNum, m u64) string {
	if a.is_zero() || m == 0 {
		return '0'
	}
	n := a.len() + 10
	unsafe {
		p := &u8(malloc_noscan(n + 1))
		mut pos := n
		mut i := a.end
		mut carry := u64(0)
		for i - a.start >= 8 {
			x := bg_parse8(a.digits, i - 8) * m + carry
			carry = x / bg_base
			$if little_endian {
				w := bg_swar8(x - carry * bg_base)
				vmemcpy(p + pos - 8, &w, 8)
			} $else {
				mut r := x - carry * bg_base
				for k in 1 .. 9 {
					p[pos - k] = u8(`0` + r % 10)
					r /= 10
				}
			}
			pos -= 8
			i -= 8
		}
		for i > a.start {
			x := u64(a.digits[i - 1] - `0`) * m + carry
			carry = x / 10
			p[pos - 1] = u8(`0` + x - carry * 10)
			pos--
			i--
		}
		for carry > 0 {
			p[pos - 1] = u8(`0` + carry % 10)
			carry /= 10
			pos--
		}
		for pos < n - 1 && p[pos] == `0` {
			pos++
		}
		len := n - pos
		if pos > 0 {
			vmemmove(p, p + pos, len)
		}
		p[len] = 0
		return p.vstring_with_len(len)
	}
}

// bg_small_value answers a magnitude of at most nine digits as its value.
fn bg_small_value(a BgNum) ?u64 {
	if a.len() > 9 {
		return none
	}
	mut v := u64(0)
	for k in a.start .. a.end {
		v = v * 10 + u64(a.digits[k] - `0`)
	}
	return v
}

// ── base-10^8 limbs ──────────────────────────────────────────────────────────

// lb_of reads a magnitude into little-endian base-10^8 limbs, no high zero
// limbs (empty for zero).
@[direct_array_access]
fn lb_of(a BgNum) []u32 {
	mut out := []u32{cap: a.len() / 8 + 1}
	mut i := a.end
	for i - a.start >= 8 {
		out << u32(bg_parse8(a.digits, i - 8))
		i -= 8
	}
	if i > a.start {
		mut v := u64(0)
		for k in a.start .. i {
			v = v * 10 + u64(a.digits[k] - `0`)
		}
		out << u32(v)
	}
	lb_trim(mut out)
	return out
}

fn lb_of_digits(s string) []u32 {
	n := bg_read(s) or { return []u32{} }
	return lb_of(n)
}

fn lb_trim(mut x []u32) {
	for x.len > 0 && x[x.len - 1] == 0 {
		x.delete_last()
	}
}

// lb_str renders limbs as digits without leading zeros ('0' for zero).
@[direct_array_access]
fn lb_str(x []u32) string {
	if x.len == 0 {
		return '0'
	}
	mut buf := []u8{len: x.len * 8}
	for k in 0 .. x.len {
		bg_write8(mut buf, (x.len - 1 - k) * 8, u64(x[k]))
	}
	return bg_finish(buf, 0)
}

fn lb_cmp(a []u32, b []u32) int {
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

// lb_mul — schoolbook product; each row carries as it goes, so every
// accumulator stays below 10^16 + 2·10^8.
@[direct_array_access]
fn lb_mul(a []u32, b []u32) []u32 {
	if a.len == 0 || b.len == 0 {
		return []u32{}
	}
	mut res := []u64{len: a.len + b.len}
	for i in 0 .. a.len {
		ai := u64(a[i])
		if ai == 0 {
			continue
		}
		mut carry := u64(0)
		for j in 0 .. b.len {
			t := res[i + j] + ai * u64(b[j]) + carry
			carry = t / bg_base
			res[i + j] = t - carry * bg_base
		}
		mut k := i + b.len
		for carry > 0 {
			t := res[k] + carry
			carry = t / bg_base
			res[k] = t - carry * bg_base
			k++
		}
	}
	mut out := []u32{len: res.len}
	for k in 0 .. res.len {
		out[k] = u32(res[k])
	}
	lb_trim(mut out)
	return out
}

// lb_mul_small — x × m for m < 10^8, as a fresh limb array.
//
// Each limb's product splits into (hi, lo) on its own, so the loop-carried
// chain is an add and a compare — not a multiply and a division by 10^8 per
// limb, which serialized the loop on the divide's latency (cx-core-data#64:
// pi-digits spent 40 % of its run here). The chain is kept to u32 values the
// compiler cannot fold back into the product (cx-core-data#69): s = lo +
// hi_prev is under 2·10^8 and independent of the carry, t = s + c, and the
// carry is the compare's flag — a u64 carry added into p - hi·10^8 + hi_prev
// let the optimizer reassociate it ahead of the multiply-subtract, a seven-
// cycle chain per limb where this one is three (pi-digits: lb_mul_small was
// 70 % of the evaluating thread's samples).
@[direct_array_access]
fn lb_mul_small(x []u32, m u64) []u32 {
	n := x.len
	mut out := []u32{len: n + 1}
	mut hi_prev := u64(0)
	mut c := u32(0)
	for k in 0 .. n {
		p := u64(x[k]) * m
		hi := p / bg_base
		s := u32(p - hi * bg_base + hi_prev)
		t := s + c
		c = u32(t >= u32(bg_base))
		out[k] = t - c * u32(bg_base)
		hi_prev = hi
	}
	out[n] = u32(hi_prev) + c
	return out
}

// lb_divmod_small — (x / d, x % d) for 1 <= d < 10^8.
@[direct_array_access]
fn lb_divmod_small(x []u32, d u64) ([]u32, u64) {
	mut q := []u32{len: x.len}
	mut rem := u64(0)
	for k := x.len - 1; k >= 0; k-- {
		cur := rem * bg_base + u64(x[k])
		q[k] = u32(cur / d)
		rem = cur % d
	}
	lb_trim(mut q)
	return q, rem
}

// lb_divmod — (u / v, u % v) for v != 0: Knuth, TAOCP vol. 2 §4.3.1,
// algorithm D, in base 10^8.
fn lb_divmod(u []u32, v []u32) ([]u32, []u32) {
	return lb_divmod_opt(u, v, true)
}

// lb_divmod_opt is lb_divmod; `want_rem` false answers the quotient and an
// empty remainder, skipping the remainder's un-normalization (`[$idiv]` asks
// only the quotient, cx-core-data#62).
@[direct_array_access]
fn lb_divmod_opt(u []u32, v []u32, want_rem bool) ([]u32, []u32) {
	if lb_cmp(u, v) < 0 {
		if !want_rem {
			return []u32{}, []u32{}
		}
		return []u32{}, u.clone()
	}
	if v.len == 1 {
		q, r := lb_divmod_small(u, u64(v[0]))
		mut rr := []u32{}
		if r > 0 {
			rr << u32(r)
		}
		return q, rr
	}
	if u.len <= v.len + 1 {
		if qr := lb_divmod_short(u, v, want_rem) {
			return qr.q, if want_rem { qr.r } else { []u32{} }
		}
	}
	n := v.len
	m := u.len - n
	d := bg_base / (u64(v[n - 1]) + 1)
	mut un := lb_mul_small(u, d) // u.len + 1 limbs
	mut vn := lb_mul_small(v, d)
	vn.delete_last() // the normalized divisor keeps n limbs
	vtop := u64(vn[n - 1])
	vnext := u64(vn[n - 2])
	mut q := []u32{len: m + 1}
	for j := m; j >= 0; j-- {
		num := u64(un[j + n]) * bg_base + u64(un[j + n - 1])
		mut qhat := num / vtop
		mut rhat := num % vtop
		for qhat >= bg_base || qhat * vnext > rhat * bg_base + u64(un[j + n - 2]) {
			qhat--
			rhat += vtop
			if rhat >= bg_base {
				break
			}
		}
		// un[j .. j+n] -= qhat × vn
		mut borrow := u64(0)
		mut carry := u64(0)
		for i in 0 .. n {
			p := qhat * u64(vn[i]) + carry
			carry = p / bg_base
			sub := p - carry * bg_base + borrow
			cur := u64(un[i + j])
			if cur >= sub {
				un[i + j] = u32(cur - sub)
				borrow = 0
			} else {
				un[i + j] = u32(cur + bg_base - sub)
				borrow = 1
			}
		}
		sub := carry + borrow
		top := u64(un[j + n])
		if top >= sub {
			un[j + n] = u32(top - sub)
		} else {
			// qhat was one too large: add the divisor back once.
			un[j + n] = u32(top + bg_base - sub)
			qhat--
			mut c := u64(0)
			for i in 0 .. n {
				s := u64(un[i + j]) + u64(vn[i]) + c
				c = if s >= bg_base { u64(1) } else { u64(0) }
				un[i + j] = u32(s - c * bg_base)
			}
			un[j + n] = u32((u64(un[j + n]) + c) % bg_base)
		}
		q[j] = u32(qhat)
	}
	lb_trim(mut q)
	if !want_rem {
		return q, []u32{}
	}
	mut rn := un[..n].clone()
	lb_trim(mut rn)
	r, _ := lb_divmod_small(rn, d)
	return q, r
}

// lb_divmod_short answers (u / v, u % v) when the quotient is below 10^8
// and v has two limbs or more — the shape of a spigot's digit step, a running
// value divided by one about as long (cx-core-data#64). The quotient is
// estimated from the top limbs in floating point (relative error near 2^-50,
// so a quotient under 10^8 is off by at most a few) and then settled exactly:
// r = u - q·v in one pass, q stepped down while r is negative and up while
// r >= v. No normalization pass over u and v, no Knuth D loop. none when the
// estimate is out of range or does not settle — algorithm D answers then.
//
// want_rem false (`[$idiv]`, cx-core-data#69): the estimate's floor IS the
// quotient whenever the estimate sits farther than its error bound from an
// integer, and then no pass runs at all — no u - q·v, no fresh limb array.
// The bound: each operand keeps its top three limbs (the top one non-zero,
// so the dropped tail is under 10^-16 of the kept value), each fold and the
// divide and the realignment round once (2^-53 each); the relative error is
// under 10^-15, and the test below allows 10^-12 of the estimate. Within it
// the exact settle below answers, as before.
struct LbQR {
	q []u32
	r []u32
}

@[direct_array_access]
fn lb_divmod_short(u []u32, v []u32, want_rem bool) ?LbQR {
	n := v.len
	if n < 2 || u.len < n || u.len > n + 1 {
		return none
	}
	base := f64(bg_base)
	mut ut := 0.0
	for k := u.len - 1; k >= 0 && k >= u.len - 3; k-- {
		ut = ut * base + f64(u[k])
	}
	mut vt := 0.0
	for k := n - 1; k >= 0 && k >= n - 3; k-- {
		vt = vt * base + f64(v[k])
	}
	// align: ut covers limbs [u.len-3 ..], vt covers [n-3 ..]
	ue := if u.len >= 3 { u.len - 3 } else { 0 }
	ve := if n >= 3 { n - 3 } else { 0 }
	mut est := ut / vt
	for _ in 0 .. ue - ve {
		est *= base
	}
	if est != est || est > 99999990.0 {
		return none
	}
	mut q := if est < 1.0 { u64(0) } else { u64(est) }
	if !want_rem {
		frac := est - f64(q)
		tol := est * 1e-12
		if frac > tol && 1.0 - frac > tol {
			mut qq := []u32{}
			if q > 0 {
				qq << u32(q)
			}
			return LbQR{
				q: qq
			}
		}
	}
	for _ in 0 .. 8 {
		r, neg := lb_sub_mul_small(u, v, q)
		if neg {
			if q == 0 {
				return none
			}
			q--
			continue
		}
		if lb_cmp(r, v) >= 0 {
			q++
			continue
		}
		mut qq := []u32{}
		if q > 0 {
			qq << u32(q)
		}
		return LbQR{
			q: qq
			r: r
		}
	}
	return none
}

// lb_sub_mul_small answers u - q·v for q < 10^8, trimmed, and whether it is
// negative (then the limbs are meaningless).
@[direct_array_access]
fn lb_sub_mul_small(u []u32, v []u32, q u64) ([]u32, bool) {
	len := if u.len > v.len { u.len } else { v.len }
	mut r := []u32{len: len}
	mut hi_prev := u64(0)
	mut borrow := u64(0)
	for i in 0 .. len {
		p := if i < v.len { q * u64(v[i]) } else { u64(0) }
		hi := p / bg_base
		sub := p - hi * bg_base + hi_prev + borrow // < 2·10^8 + 1
		cur := if i < u.len { u64(u[i]) } else { u64(0) }
		if cur >= sub {
			r[i] = u32(cur - sub)
			borrow = 0
		} else if cur + bg_base >= sub {
			r[i] = u32(cur + bg_base - sub)
			borrow = 1
		} else {
			r[i] = u32(cur + 2 * bg_base - sub)
			borrow = 2
		}
		hi_prev = hi
	}
	if hi_prev + borrow != 0 {
		return []u32{}, true
	}
	lb_trim(mut r)
	return r, false
}

// dg_divmod_fast is dg_divmod's contract on limbs: a and b digit strings
// without leading zeros, b != '0'; answers (quotient, remainder), each without
// leading zeros ('0' for zero); a < b answers ('0', a).
fn dg_divmod_fast(a string, b string) (string, string) {
	if dg_cmp(a, b) < 0 {
		return '0', a
	}
	q, r := lb_divmod(lb_of_digits(a), lb_of_digits(b))
	return lb_str(q), lb_str(r)
}

// dg_mul_fast is dg_mul's contract: '0' when either is '0', otherwise the
// product's digits without leading zeros.
fn dg_mul_fast(a BgNum, b BgNum) string {
	if a.is_zero() || b.is_zero() {
		return '0'
	}
	if m := bg_small_value(b) {
		return bg_mul_small(a, m)
	}
	if m := bg_small_value(a) {
		return bg_mul_small(b, m)
	}
	return lb_str(lb_mul(lb_of(a), lb_of(b)))
}

// ── the image-level lane ─────────────────────────────────────────────────────

// bg_aligned answers `n` scaled up to `scale` fraction digits (zeros appended)
// as a magnitude, the way cx_exact_add_signed aligns before it adds.
fn bg_aligned(n BgNum, scale int) BgNum {
	if n.scale >= scale {
		return n
	}
	digits := n.digits[n.start..n.end] + '0'.repeat(scale - n.scale)
	if n.is_zero() {
		return BgNum{
			neg:    false
			digits: digits
			start:  digits.len
			end:    digits.len
			scale:  scale
		}
	}
	return BgNum{
		neg:    n.neg
		digits: digits
		start:  0
		end:    digits.len
		scale:  scale
	}
}

// exact_big_add_signed mirrors cx_exact_add_signed: align to the wider scale,
// add magnitudes on like signs, otherwise subtract the smaller from the larger
// under the larger's sign; equal magnitudes of unlike sign are the
// non-negative zero.
fn exact_big_add_signed(a0 BgNum, b0 BgNum) string {
	sc := if a0.scale > b0.scale { a0.scale } else { b0.scale }
	a := bg_aligned(a0, sc)
	b := bg_aligned(b0, sc)
	if a.neg == b.neg {
		d := bg_add(a, b)
		return exact_render_fast(a.neg && d != '0', d, sc)
	}
	c := bg_cmp(a, b)
	if c == 0 {
		return exact_render_fast(false, '0', sc)
	}
	if c > 0 {
		return exact_render_fast(a.neg, bg_sub(a, b), sc)
	}
	return exact_render_fast(b.neg, bg_sub(b, a), sc)
}

// exact_big_add / exact_big_sub / exact_big_mul answer what
// cx_exact_add_digits / _sub_digits / _mul_digits answer, or none for an image
// this lane does not model.
fn exact_big_add(a string, b string) ?string {
	na := bg_read(a)?
	nb := bg_read(b)?
	return exact_big_add_signed(na, nb)
}

fn exact_big_sub(a string, b string) ?string {
	na := bg_read(a)?
	nb := bg_read(b)?
	nneg := BgNum{
		neg:    !nb.neg && !nb.is_zero()
		digits: nb.digits
		start:  nb.start
		end:    nb.end
		scale:  nb.scale
	}
	return exact_big_add_signed(na, nneg)
}

fn exact_big_mul(a string, b string) ?string {
	na := bg_read(a)?
	nb := bg_read(b)?
	d := dg_mul_fast(na, nb)
	return exact_render_fast(na.neg != nb.neg && !na.is_zero() && !nb.is_zero(), d,
		na.scale + nb.scale)
}

// ── integral division and comparison on images (cx-core-data#62) ─────────────
//
// `[$idiv]`, `%`, the int-divmod lane and every exact comparison read their
// images through cx_exact_parse / exact_split, which scan each image for a
// point with string.index, trim it and re-concatenate it — on a pi-digits
// spigot that was 40 % of the run beside the division itself. These read the
// images with bg_read (no copy for an integer image) and divide on limbs; the
// answers are the digit path's (numeric_exact.v, the ORACLE), and
// numeric_exact_big_test.v compares them on random operands.

// bg_digit_at answers the magnitude digit at position k counted from the
// most significant one, with the number scaled up to `scale` fraction digits
// (positions past the authored digits read '0').
@[direct_array_access; inline]
fn bg_digit_at(n BgNum, k int) u8 {
	p := n.start + k
	return if p < n.end { n.digits[p] } else { `0` }
}

// bg_cmp_scaled compares two magnitudes of any scales mathematically, without
// aligning (copying) either.
@[direct_array_access]
fn bg_cmp_scaled(a BgNum, b BgNum) int {
	if a.is_zero() || b.is_zero() {
		if a.is_zero() && b.is_zero() {
			return 0
		}
		return if a.is_zero() { -1 } else { 1 }
	}
	sc := if a.scale > b.scale { a.scale } else { b.scale }
	la := a.len() + sc - a.scale
	lb := b.len() + sc - b.scale
	if la != lb {
		return if la < lb { -1 } else { 1 }
	}
	for k in 0 .. la {
		ca := bg_digit_at(a, k)
		cb := bg_digit_at(b, k)
		if ca != cb {
			return if ca < cb { -1 } else { 1 }
		}
	}
	return 0
}

// exact_big_cmp answers cx_exact_num_cmp, or none for an image the lane does
// not model.
fn exact_big_cmp(a string, b string) ?int {
	na := bg_read(a)?
	nb := bg_read(b)?
	if na.neg != nb.neg {
		return if na.neg { -1 } else { 1 }
	}
	mag := bg_cmp_scaled(na, nb)
	return if na.neg { -mag } else { mag }
}

// exact_big_divmod_parts aligns two images to their common scale and divides
// the integer magnitudes: (a, b, common scale, quotient digits, remainder
// digits); none for an image the lane does not model or a zero divisor (the
// digit path answers both).
fn exact_big_divmod_parts(a string, b string, want_rem bool) ?(BgNum, BgNum, int, string, string) {
	na := bg_read(a)?
	nb := bg_read(b)?
	if nb.is_zero() {
		return none
	}
	sc := if na.scale > nb.scale { na.scale } else { nb.scale }
	aa := bg_aligned(na, sc)
	bb := bg_aligned(nb, sc)
	if bg_cmp(aa, bb) < 0 {
		r := if want_rem && !aa.is_zero() { aa.digits[aa.start..aa.end] } else { '0' }
		return na, nb, sc, '0', r
	}
	q, r := lb_divmod_opt(lb_of(aa), lb_of(bb), want_rem)
	return na, nb, sc, lb_str(q), if want_rem { lb_str(r) } else { '0' }
}

// exact_big_idiv answers cx_exact_idiv_digits.
fn exact_big_idiv(a string, b string) ?string {
	na, nb, _, q, _ := exact_big_divmod_parts(a, b, false)?
	return exact_render_fast(na.neg != nb.neg && q != '0', q, 0)
}

// exact_big_mod answers cx_exact_mod_digits.
fn exact_big_mod(a string, b string) ?string {
	na, _, sc, _, r := exact_big_divmod_parts(a, b, true)?
	return exact_render_fast(na.neg && r != '0', r, sc)
}

// exact_big_int_divmod answers cx_exact_int_divmod_digits for two integer
// images (a scaled image declines: the digit path's refusal answers it).
fn exact_big_int_divmod(a string, b string) ?(string, string) {
	na, nb, sc, q, r := exact_big_divmod_parts(a, b, true)?
	if sc != 0 || na.scale != 0 || nb.scale != 0 {
		return none
	}
	qs := if na.neg != nb.neg && q != '0' { '-' + q } else { q }
	rs := if na.neg && r != '0' { '-' + r } else { r }
	return qs, rs
}

// ── bigints held as their value (cx-core-data#62) ────────────────────────────
//
// A bigint scalar built by exact arithmetic carries BigLimbs (ast.v: sv_big,
// node_flag_big) — the base-10^8 limbs the lanes above compute on — so a fold
// over long integers no longer reads each operand's decimal image into limbs
// and renders the answer back on every operation. The image is rendered when
// something asks for the string. Every answer here is the image lane's
// (numeric_exact_big_test.v compares them on random operands).

// big_image renders a bigint's decimal image (the canonical form the image
// lane answers: no leading zeros, a sign only on a non-zero negative).
pub fn big_image(b &BigLimbs) string {
	d := bl_str(b.limbs)
	return if b.neg && b.limbs.len > 0 { '-' + d } else { d }
}

fn big_make(neg bool, limbs []u64) &BigLimbs {
	if limbs.len == 0 {
		return &BigLimbs{}
	}
	return &BigLimbs{
		neg:   neg
		limbs: limbs
	}
}

// big_from_i64 answers an int's limbs.
pub fn big_from_i64(v i64) &BigLimbs {
	if v == 0 {
		return &BigLimbs{}
	}
	neg := v < 0
	// the magnitude as u64 (i64's minimum has no positive i64): one limb
	m := if neg { u64(-(v + 1)) + 1 } else { u64(v) }
	mut out := []u64{cap: 1 + big_slack}
	out << m
	return big_make(neg, out)
}

// big_from_image reads an INTEGER image (an optional sign, digits, no point)
// as limbs; none for anything else.
pub fn big_from_image(img string) ?&BigLimbs {
	n := bg_read(img)?
	if n.scale != 0 {
		return none
	}
	return big_make(n.neg, bl_of(n))
}

// big_to_i64 answers the value when it fits an i64.
pub fn big_to_i64(b &BigLimbs) ?i64 {
	if b.limbs.len > 1 {
		return none
	}
	m := if b.limbs.len == 1 { b.limbs[0] } else { u64(0) }
	if b.neg {
		if m > u64(9223372036854775808) {
			return none
		}
		return if m == u64(9223372036854775808) { i64(-9223372036854775807 - 1) } else { -i64(m) }
	}
	if m > u64(9223372036854775807) {
		return none
	}
	return i64(m)
}

// lb_add — |a| + |b|.
@[direct_array_access]
fn lb_add(a0 []u32, b0 []u32) []u32 {
	a := if a0.len >= b0.len { a0 } else { b0 }
	b := if a0.len >= b0.len { b0 } else { a0 }
	mut out := []u32{len: a.len + 1}
	mut carry := u32(0)
	for k in 0 .. b.len {
		mut t := a[k] + b[k] + carry
		carry = 0
		if t >= u32(bg_base) {
			t -= u32(bg_base)
			carry = 1
		}
		out[k] = t
	}
	for k in b.len .. a.len {
		mut t := a[k] + carry
		carry = 0
		if t >= u32(bg_base) {
			t -= u32(bg_base)
			carry = 1
		}
		out[k] = t
	}
	out[a.len] = carry
	lb_trim(mut out)
	return out
}

// lb_sub — |a| - |b| for |a| >= |b|.
@[direct_array_access]
fn lb_sub(a []u32, b []u32) []u32 {
	mut out := []u32{len: a.len}
	mut borrow := u32(0)
	for k in 0 .. a.len {
		bk := if k < b.len { b[k] } else { u32(0) }
		sub := bk + borrow
		if a[k] >= sub {
			out[k] = a[k] - sub
			borrow = 0
		} else {
			out[k] = a[k] + u32(bg_base) - sub
			borrow = 1
		}
	}
	lb_trim(mut out)
	return out
}

// big_add / big_sub / big_mul — the signed integer operations.
pub fn big_add(a &BigLimbs, b &BigLimbs) &BigLimbs {
	if a.neg == b.neg {
		return big_make(a.neg, bl_add(a.limbs, b.limbs))
	}
	c := bl_cmp(a.limbs, b.limbs)
	if c == 0 {
		return &BigLimbs{}
	}
	if c > 0 {
		return big_make(a.neg, bl_sub(a.limbs, b.limbs))
	}
	return big_make(b.neg, bl_sub(b.limbs, a.limbs))
}

pub fn big_sub(a &BigLimbs, b &BigLimbs) &BigLimbs {
	if b.limbs.len == 0 {
		// a fresh record, never the operand: an answer of + - x is one no
		// name holds, and big_addsub_owned may reuse it (cx-core-data#69)
		return big_make(a.neg, a.limbs.clone())
	}
	return big_add(a, &BigLimbs{
		neg:   !b.neg
		limbs: b.limbs
	})
}

pub fn big_mul(a &BigLimbs, b &BigLimbs) &BigLimbs {
	if a.limbs.len == 0 || b.limbs.len == 0 {
		return &BigLimbs{}
	}
	neg := a.neg != b.neg
	if b.limbs.len == 1 {
		p := bl_mul_small(a.limbs, b.limbs[0])
		return big_make(neg, p)
	}
	if a.limbs.len == 1 {
		p := bl_mul_small(b.limbs, a.limbs[0])
		return big_make(neg, p)
	}
	return big_make(neg, bl_mul(a.limbs, b.limbs))
}

// big_idiv — trunc(a / b), none for a zero divisor.
pub fn big_idiv(a &BigLimbs, b &BigLimbs) ?&BigLimbs {
	if b.limbs.len == 0 {
		return none
	}
	q, _ := bl_divmod(a.limbs, b.limbs, false)
	return big_make(a.neg != b.neg, q)
}

// big_mod — a - b * trunc(a / b), the sign of the dividend; none for a zero
// divisor.
pub fn big_mod(a &BigLimbs, b &BigLimbs) ?&BigLimbs {
	if b.limbs.len == 0 {
		return none
	}
	_, r := bl_divmod(a.limbs, b.limbs, true)
	return big_make(a.neg, r)
}

// big_cmp — -1, 0, +1.
pub fn big_cmp(a &BigLimbs, b &BigLimbs) int {
	if a.neg != b.neg {
		return if a.neg { -1 } else { 1 }
	}
	c := bl_cmp(a.limbs, b.limbs)
	return if a.neg { -c } else { c }
}

// ── owned operands (cx-core-data#69) ─────────────────────────────────────────
//
// The `_owned` operations answer what big_add / big_sub / big_mul answer, and
// may build that answer in an operand's own limb buffer and record when the
// caller says it holds the only reference to it (own_a / own_b): the value an
// inner `[* 2 $num]` just answered and the outer `[+ $acc …]` consumes, which
// no name holds. pi-digits' spigot step is nine of these over limb arrays of
// several KB; four of them consume a temporary, so building in place drops
// almost half of the bytes the step allocates (and the collections they pace).
// An operand that is not owned is never written, and an answer is never an
// unowned operand's record (`x - 0` copies), so an answer is always owned by
// its caller. Fresh buffers carry big_slack limbs of room, so a chain of
// in-place steps (`[* [+ $acc [* 2 $num]] $odd]`) grows without reallocating.

const big_slack = 3

// big_rec answers an owned operand's record for reuse (a cast away from the
// shared-reference type: the caller's ownership is the licence to write).
@[inline]
fn big_rec(a &BigLimbs) &BigLimbs {
	return unsafe { &BigLimbs(voidptr(a)) }
}

// big_answer stores limbs and a sign in `rec` when owned, else a new record.
@[inline]
fn big_answer(rec &BigLimbs, own bool, neg bool, limbs []u64) &BigLimbs {
	if limbs.len == 0 {
		if own {
			mut t := unsafe { big_rec(rec) }
			t.neg = false
			unsafe {
				t.limbs.len = 0
			}
			return t
		}
		return &BigLimbs{}
	}
	if own {
		mut t := unsafe { big_rec(rec) }
		t.neg = neg
		t.limbs = limbs
		return t
	}
	return &BigLimbs{
		neg:   neg
		limbs: limbs
	}
}

// big_copy answers a fresh record holding a's value, negated when `negate`.
@[direct_array_access]
fn big_copy(a &BigLimbs, negate bool) &BigLimbs {
	if a.limbs.len == 0 {
		return &BigLimbs{}
	}
	n := a.limbs.len
	mut out := []u64{len: n, cap: n + big_slack}
	for k in 0 .. n {
		out[k] = a.limbs[k]
	}
	return &BigLimbs{
		neg:   a.neg != negate
		limbs: out
	}
}

// lb_mul_small_to writes x × m (m < 10^8) into dst, trimmed; dst may be x
// (each limb is read before it is written) and has room for x.len + 1.
@[direct_array_access]
fn lb_mul_small_to(mut dst []u32, x []u32, m u64) {
	n := x.len
	unsafe {
		dst.len = n
	}
	mut hi_prev := u64(0)
	mut c := u32(0)
	for k in 0 .. n {
		p := u64(x[k]) * m
		hi := p / bg_base
		s := u32(p - hi * bg_base + hi_prev)
		t := s + c
		c = u32(t >= u32(bg_base))
		dst[k] = t - c * u32(bg_base)
		hi_prev = hi
	}
	top := u32(hi_prev) + c
	if top != 0 {
		unsafe {
			dst.len = n + 1
		}
		dst[n] = top
	}
	lb_trim(mut dst)
}

// big_mul_small_owned answers a × m for any word m > 0 with the sign `neg`.
fn big_mul_small_owned(a &BigLimbs, own bool, m u64, neg bool) &BigLimbs {
	n := a.limbs.len
	if n == 0 || m == 0 {
		return big_answer(a, own, false, []u64{})
	}
	if own && a.limbs.cap > n {
		mut t := unsafe { big_rec(a) }
		bl_mul_small_to(mut t.limbs, t.limbs, m)
		t.neg = neg
		return t
	}
	mut out := big_spare_take(n + 1, n + 1 + big_slack)
	bl_mul_small_to(mut out, a.limbs, m)
	return big_answer(a, false, neg, out)
}

// big_mul_i64_owned answers a × m (one 128-bit product per limb).
pub fn big_mul_i64_owned(a &BigLimbs, own bool, m i64) &BigLimbs {
	if m == 0 || a.limbs.len == 0 {
		return big_answer(a, own, false, []u64{})
	}
	neg := a.neg != (m < 0)
	// any i64 is one limb (i64's minimum has no positive i64)
	mag := if m < 0 { u64(-(m + 1)) + 1 } else { u64(m) }
	return big_mul_small_owned(a, own, mag, neg)
}

// big_mul_owned answers a × b.
pub fn big_mul_owned(a &BigLimbs, own_a bool, b &BigLimbs, own_b bool) &BigLimbs {
	if a.limbs.len == 0 || b.limbs.len == 0 {
		return big_answer(a, own_a, false, []u64{})
	}
	neg := a.neg != b.neg
	if b.limbs.len == 1 {
		return big_mul_small_owned(a, own_a, u64(b.limbs[0]), neg)
	}
	if a.limbs.len == 1 {
		return big_mul_small_owned(b, own_b, u64(a.limbs[0]), neg)
	}
	return big_make(neg, bl_mul(a.limbs, b.limbs))
}

// lb_add_to writes |x| + |y| into dst (room for max(len) + 1); dst may be x
// or y. The lengths are read before dst's is set.
@[direct_array_access]
fn lb_add_to(mut dst []u32, x []u32, y []u32) {
	xl := x.len
	yl := y.len
	long := if xl >= yl { xl } else { yl }
	short := if xl >= yl { yl } else { xl }
	unsafe {
		dst.len = long + 1
	}
	mut carry := u32(0)
	for k in 0 .. short {
		mut t := x[k] + y[k] + carry
		carry = 0
		if t >= u32(bg_base) {
			t -= u32(bg_base)
			carry = 1
		}
		dst[k] = t
	}
	if xl >= yl {
		for k in short .. long {
			mut t := x[k] + carry
			carry = 0
			if t >= u32(bg_base) {
				t -= u32(bg_base)
				carry = 1
			}
			dst[k] = t
		}
	} else {
		for k in short .. long {
			mut t := y[k] + carry
			carry = 0
			if t >= u32(bg_base) {
				t -= u32(bg_base)
				carry = 1
			}
			dst[k] = t
		}
	}
	dst[long] = carry
	lb_trim(mut dst)
}

// lb_sub_to writes |x| - |y| (|x| >= |y|) into dst (room for x.len); dst
// may be x or y.
@[direct_array_access]
fn lb_sub_to(mut dst []u32, x []u32, y []u32) {
	xl := x.len
	yl := y.len
	unsafe {
		dst.len = xl
	}
	mut borrow := u32(0)
	for k in 0 .. xl {
		sub := (if k < yl { y[k] } else { u32(0) }) + borrow
		xk := x[k]
		if xk >= sub {
			dst[k] = xk - sub
			borrow = 0
		} else {
			dst[k] = xk + u32(bg_base) - sub
			borrow = 1
		}
	}
	lb_trim(mut dst)
}

// big_addsub_owned answers a + b, or a - b when `sub_b`.
pub fn big_addsub_owned(a &BigLimbs, own_a bool, b &BigLimbs, own_b bool, sub_b bool) &BigLimbs {
	bneg := b.neg != sub_b
	if b.limbs.len == 0 {
		return if own_a { a } else { big_copy(a, false) }
	}
	if a.limbs.len == 0 {
		if own_b {
			mut t := unsafe { big_rec(b) }
			t.neg = bneg
			return t
		}
		return big_copy(b, sub_b)
	}
	al := a.limbs.len
	bl := b.limbs.len
	if a.neg == bneg {
		need := (if al >= bl { al } else { bl }) + 1
		if own_a && a.limbs.cap >= need {
			mut t := unsafe { big_rec(a) }
			bl_add_to(mut t.limbs, t.limbs, b.limbs)
			return t
		}
		if own_b && b.limbs.cap >= need {
			mut t := unsafe { big_rec(b) }
			bl_add_to(mut t.limbs, a.limbs, t.limbs)
			t.neg = a.neg
			return t
		}
		mut out := big_spare_take(need, need + big_slack)
		bl_add_to(mut out, a.limbs, b.limbs)
		return &BigLimbs{
			neg:   a.neg
			limbs: out
		}
	}
	c := bl_cmp(a.limbs, b.limbs)
	if c == 0 {
		if own_a {
			return big_answer(a, true, false, []u64{})
		}
		return big_answer(b, own_b, false, []u64{})
	}
	// |big| - |small|, the sign of the larger magnitude
	neg := if c > 0 { a.neg } else { bneg }
	need := if c > 0 { al } else { bl }
	if own_a && a.limbs.cap >= need {
		mut t := unsafe { big_rec(a) }
		if c > 0 {
			bl_sub_to(mut t.limbs, t.limbs, b.limbs)
		} else {
			bl_sub_to(mut t.limbs, b.limbs, t.limbs)
		}
		t.neg = neg
		return t
	}
	if own_b && b.limbs.cap >= need {
		mut t := unsafe { big_rec(b) }
		if c > 0 {
			bl_sub_to(mut t.limbs, a.limbs, t.limbs)
		} else {
			bl_sub_to(mut t.limbs, t.limbs, a.limbs)
		}
		t.neg = neg
		return t
	}
	mut out := big_spare_take(need, need + big_slack)
	if c > 0 {
		bl_sub_to(mut out, a.limbs, b.limbs)
	} else {
		bl_sub_to(mut out, b.limbs, a.limbs)
	}
	return &BigLimbs{
		neg:   neg
		limbs: out
	}
}

// big_release hands a dead owned operand's limb buffer back to the
// allocator (the `[$idiv T $den]` whose T no name holds): the bytes count
// against the next collection's pacing as freed, not as live garbage.
pub fn big_release(a &BigLimbs) {
	if a.limbs.cap == 0 {
		return
	}
	mut t := unsafe { big_rec(a) }
	big_spare_put(t.limbs)
	unsafe {
		t.limbs = []u64{}
	}
}

// ── limb spares (cx-private#2052) ────────────────────────────────────────────
//
// big_release keeps a dead buffer as a spare, and a fresh answer of the
// owned operations (big_spare_take) builds in the smallest spare it fits.
// An explicit free took the buffer's bytes out of the collector's pacing
// count but left its span in use until a sweep, and pi-digits' spigot frees
// what it allocates, so no collection came: 1,448 fresh 5-page answers in
// one cycle at 10,000 digits (70 MB peak vs Go 11 MB). A spare the table
// has no room for, or a smaller one it evicts, is ordinary garbage the
// collector paces. The table hangs off a const pointer (the collector scans
// it) under a spin lock: [par] workers release and take too.

const big_spare_n = 4

@[heap]
struct BigSpares {
mut:
	held u64
	bufs [big_spare_n][]u64
}

const big_spares_tab = &BigSpares{}

// big_spares answers the table (a const pointer, as pvec_twin_lock: the
// module builds without -enable-globals in its one-file test runs)
@[inline]
fn big_spares() &BigSpares {
	return unsafe { &BigSpares(big_spares_tab) }
}

@[inline]
fn big_spares_lock() {
	for C.atomic_exchange_u64(voidptr(&big_spares_tab.held), 1) != 0 {
	}
}

@[inline]
fn big_spares_unlock() {
	C.atomic_store_u64(voidptr(&big_spares_tab.held), 0)
}

// big_spare_put keeps BUF in a free row, else in place of the smallest spare
// when BUF is larger (a number grows; a smaller buffer serves no later one).
fn big_spare_put(buf []u64) {
	if buf.cap <= big_slack {
		return
	}
	mut sp := big_spares()
	big_spares_lock()
	mut low := -1
	for k in 0 .. big_spare_n {
		c := sp.bufs[k].cap
		if c == 0 {
			low = k
			break
		}
		if c < buf.cap && (low < 0 || c < sp.bufs[low].cap) {
			low = k
		}
	}
	if low >= 0 {
		sp.bufs[low] = buf
	}
	big_spares_unlock()
}

// big_spare_take answers a buffer of length NEED (stale limbs: the caller's
// `_to` routine writes them): the smallest spare whose room holds NEED, else
// a fresh one with ROOM limbs.
fn big_spare_take(need int, room int) []u64 {
	mut sp := big_spares()
	big_spares_lock()
	mut best := -1
	for k in 0 .. big_spare_n {
		c := sp.bufs[k].cap
		if c >= need && (best < 0 || c < sp.bufs[best].cap) {
			best = k
		}
	}
	if best >= 0 {
		mut out := sp.bufs[best]
		sp.bufs[best] = []u64{}
		big_spares_unlock()
		unsafe {
			out.len = need
		}
		return out
	}
	big_spares_unlock()
	return []u64{len: need, cap: room}
}

// cx_exact_int_limbs answers an exact-family INTEGER operand's limbs: an
// int, a bigint held as its value, or a bigint image without a point; none
// for a decimal or anything else (the image lane answers those).
pub fn cx_exact_int_limbs(sn ScalarNode) ?&BigLimbs {
	match sn.data_type {
		.int_type {
			if sn.value.is_int() {
				return big_from_i64(sn.value.int_value())
			}
			return none
		}
		.bigint_type {
			if b := sn.value.big_limbs() {
				return b
			}
			if sn.value.is_string() {
				return big_from_image(sn.value.string_value())
			}
			return none
		}
		else {
			return none
		}
	}
}

// mk_bigint answers a bigint scalar node held as its limbs.
pub fn mk_bigint(b &BigLimbs) Node {
	return mk_scalar(.bigint_type, sv_big(b))
}
