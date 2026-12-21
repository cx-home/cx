module code

import cx
import math
import math.big
import strconv

// stdlib_math.v — native primitives backing the `cx-stdlib/math` module
// (spec/03-approved/stdlib/math.md). Most of the surface (trig, hyperbolic, exact
// banker's rounding, the statistical estimators, deterministic
// Miller-Rabin, two's-complement wrapping arithmetic, IEEE-754 predicates
// and constants) is not expressible as a pure CX `[?def]` body, so the
// bundle bodies (stdlib_src_math) forward to the `math-*` primitives
// dispatched here. A handful of bodies reuse the language-core builtins
// (sqrt / cbrt / exp / log / log2 / log10 / pow / abs / min / max /
// floor / ceiling) directly. See stdlib_dispatch.v for the chain line.
//
// All math functions are PURE — no capability gating.
//
// Errors are VALUE nodes (mk_err, eval.v): the spec §5 codes
// CXER3000..CXER3003. The conformance runner matches the bare code in
// `out-err`. Domain errors on real-valued functions return NaN per
// IEEE-754 (never raise) where the spec says so.

// ── error codes (spec §5) ────────────────────────────────────────────
const math_err_overflow = 'cx-err:CXER3000' // E_MATH_OVERFLOW
const math_err_empty     = 'cx-err:CXER3001' // E_MATH_EMPTY_SEQUENCE
const math_err_domain    = 'cx-err:CXER3003' // E_MATH_DOMAIN_ERROR

const math_i64_max = i64(9223372036854775807)
const math_i64_min = i64(-9223372036854775807 - 1)

// ── scalar builders ──────────────────────────────────────────────────

fn math_float(f f64) cx.Node {
	return cx.mk_float(f)
}

fn math_int(i i64) cx.Node {
	return cx.mk_int(i)
}

fn math_bool(b bool) cx.Node {
	return cx.mk_bool(b)
}

// ── argument readers ─────────────────────────────────────────────────

fn math_arg_f64(n cx.Node) ?f64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.float_kind { return v.float_value() }
			.int_kind { return f64(v.int_value()) }
			else {}
		}
	}
	note_operand_fault('math', 'math-', 'number', n)
	return none
}

// math_bit_op_names — the §3.5 bit operations, int-only (#1821 §2).
const math_bit_op_names = ['math-bit-and', 'math-bit-or', 'math-bit-xor', 'math-bit-not',
	'math-bit-shift-left', 'math-bit-shift-right', 'math-popcount', 'math-leading-zeros',
	'math-trailing-zeros']

fn math_arg_i64(n cx.Node) ?i64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.int_kind { return v.int_value() }
			.float_kind { return i64(v.float_value()) }
			else {}
		}
	}
	note_operand_fault('math', 'math-', 'int', n)
	return none
}

// math_arg_is_int reports whether the node is an int-typed scalar (used
// for kind-preserving ops like abs / min / max / clamp).
fn math_arg_is_int(n cx.Node) bool {
	if n.is_scalar_node() {
		return n.scalar_value().is_int()
	}
	return false
}

// math_items extracts the materialized item list of any sequence-shaped
// node: a __cx_seq__ / __cx_arr__ element, a bare anonymous element, or
// an eager IteratorNode whose memo carries the items.
fn math_items(n cx.Node) []cx.Node {
	match n.kind() {
		.element {
			n_el := n.element()
			if n_el.name == '__cx_seq__' || n_el.name == '__cx_arr__' || n_el.name == '' {
				return n_el.items
			}
		}
		.sequence_node {
			n_seq := n.sequence_node()
			return n_seq.items
		}
		.array_node {
			n_arr := n.array_node()
			return n_arr.items
		}
		.iterator_node {
			// #1238: a combinator iterator is LAZY — force it; its memo alone was only
			// complete under the retired eager construction.
			return iterate(n)
		}
		else {}
	}
	return []cx.Node{}
}

// math_seq_floats reads a sequence arg into an []f64 (ints promote).
fn math_seq_floats(n cx.Node) []f64 {
	mut out := []f64{}
	for it in math_items(n) {
		if f := math_arg_f64(it) {
			out << f
		}
	}
	return out
}

// math_has_exact_kind reports whether a $math: argument carries an
// exact-family scalar (decimal / bigint) — either as the argument itself or
// as an item of a sequence-shaped one (CO-14). One level of items is the
// whole story: `math_items` is exactly the view the statistical verbs fold
// over, so anything it can reach is an operand and anything it cannot is
// not.
fn math_has_exact_kind(n cx.Node) bool {
	if n.is_scalar_node() {
		return n.scalar_kind() == cx.ScalarType.decimal_type
			|| n.scalar_kind() == cx.ScalarType.bigint_type
	}
	for it in math_items(n) {
		if it.is_scalar_node() {
			if it.scalar_kind() == cx.ScalarType.decimal_type
				|| it.scalar_kind() == cx.ScalarType.bigint_type {
				return true
			}
		}
	}
	return false
}

// math_seq_all_int reports whether every item of the sequence is an
// int-typed scalar (sum / product preserve int when closed over ints).
fn math_seq_all_int(n cx.Node) bool {
	items := math_items(n)
	if items.len == 0 {
		return false
	}
	for it in items {
		if !math_arg_is_int(it) {
			return false
		}
	}
	return true
}

// ── rounding helpers ─────────────────────────────────────────────────

// math_round_half_even — banker's rounding (IEEE-754 round-half-to-even).
fn math_round_half_even(x f64) i64 {
	f := math.floor(x)
	diff := x - f
	if diff < 0.5 {
		return i64(f)
	}
	if diff > 0.5 {
		return i64(f) + 1
	}
	// exactly halfway → round to even
	lo := i64(f)
	if lo % 2 == 0 {
		return lo
	}
	return lo + 1
}

// math_round_half_up — commercial rounding (half-away-from-zero).
fn math_round_half_up(x f64) i64 {
	if x >= 0 {
		return i64(math.floor(x + 0.5))
	}
	return -i64(math.floor(-x + 0.5))
}

// ── statistics helpers ───────────────────────────────────────────────

fn math_sum_f(xs []f64) f64 {
	mut s := 0.0
	for x in xs {
		s += x
	}
	return s
}

fn math_mean_f(xs []f64) f64 {
	return math_sum_f(xs) / f64(xs.len)
}

// math_variance returns the variance; sample (N-1) when `sample`, else
// population (N).
fn math_variance(xs []f64, sample bool) f64 {
	n := xs.len
	m := math_mean_f(xs)
	// each squared deviation rounded before it is added: `acc += d * d` is one C expression the
	// compiler may contract into a fused multiply-add, and the aggregate kernels must answer what
	// this answers (cx-core-code#210)
	mut acc := 0.0
	for x in xs {
		d := x - m
		sq := d * d
		acc += sq
	}
	denom := if sample { f64(n - 1) } else { f64(n) }
	return acc / denom
}

// math_percentile — linear interpolation between closest ranks (the
// canonical "type 7" / NIST method), p in [0,100].
fn math_percentile(xs []f64, p f64) f64 {
	mut s := xs.clone()
	s.sort()
	n := s.len
	if n == 1 {
		return s[0]
	}
	rank := (p / 100.0) * f64(n - 1)
	lo := int(math.floor(rank))
	hi := int(math.ceil(rank))
	if lo == hi {
		return s[lo]
	}
	frac := rank - f64(lo)
	return s[lo] + frac * (s[hi] - s[lo])
}

// ── number theory ────────────────────────────────────────────────────

fn math_gcd(a i64, b i64) i64 {
	mut x := if a < 0 { -a } else { a }
	mut y := if b < 0 { -b } else { b }
	for y != 0 {
		x, y = y, x % y
	}
	return x
}

// math_mulmod computes (a*b) mod m without 128-bit overflow (binary mul).
fn math_mulmod(a u64, b u64, m u64) u64 {
	mut result := u64(0)
	mut x := a % m
	mut y := b
	for y > 0 {
		if y & 1 == 1 {
			result = (result + x) % m
		}
		x = (x * 2) % m
		y >>= 1
	}
	return result
}

fn math_powmod(base u64, exp u64, m u64) u64 {
	mut result := u64(1)
	mut b := base % m
	mut e := exp
	for e > 0 {
		if e & 1 == 1 {
			result = math_mulmod(result, b, m)
		}
		b = math_mulmod(b, b, m)
		e >>= 1
	}
	return result
}

// math_is_prime — deterministic Miller-Rabin over the fixed witness set
// {2,3,5,7,11,13,17,19,23,29,31,37}, exact across the int64 range
// (spec §3.7).
fn math_is_prime(n i64) bool {
	if n < 2 {
		return false
	}
	small := [i64(2), 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37]
	for p in small {
		if n == p {
			return true
		}
		if n % p == 0 {
			return false
		}
	}
	// write n-1 = d * 2^r
	un := u64(n)
	mut d := un - 1
	mut r := 0
	for d & 1 == 0 {
		d >>= 1
		r++
	}
	for a in small {
		mut x := math_powmod(u64(a), d, un)
		if x == 1 || x == un - 1 {
			continue
		}
		mut composite := true
		for _ in 0 .. r - 1 {
			x = math_mulmod(x, x, un)
			if x == un - 1 {
				composite = false
				break
			}
		}
		if composite {
			return false
		}
	}
	return true
}

// math_factorial — exact for 0..20; n>20 overflows int64 (spec §3.7).
fn math_factorial(n i64) ?i64 {
	if n < 0 {
		return none
	}
	if n > 20 {
		return none // overflow sentinel
	}
	mut acc := i64(1)
	mut i := i64(2)
	for i <= n {
		acc *= i
		i++
	}
	return acc
}

// ── dispatch ─────────────────────────────────────────────────────────


// math_div_decimal — the rounding-context division (stream 11 §5 / L44;
// #683): `[$math:div-decimal $a $b {scale: N mode: :half-up}]` — the exact
// quotient rounded to `scale` digits AFTER THE POINT per `mode` (:half-up |
// :half-even | :down | :up); `{precision: N mode: …}` rounds it to N
// SIGNIFICANT digits instead, keeping no more integer digits than that
// (GAPS-1, #1810 §16: the option is named for what it fixes — `scale` as
// SQL's DECIMAL(p, s) and Python's decimal name the places after the point,
// `precision` the significant digits; gap-166-div-decimal-precision). A
// context names exactly one of the two. This is the ONLY way to divide a
// non-terminating decimal quotient; the bare `[/ …]` operator stays
// exact-or-CXER3002.
fn math_div_decimal(args []cx.Node) cx.Node {
	if args.len < 3 {
		return mk_err('cx-err:CXER0108', 'E_ARG: div-decimal expects (a, b, {scale: N mode: :half-up|:half-even|:down|:up}) — or {precision: N mode: …} for N significant digits')
	}
	// cx-private#1812 section 1 (RULED: GAPS-1; stdlib README §4.1): the
	// rounding context's key set is closed — scale:, precision:, mode: (math.md §3.1);
	// any other key is refused by name under cx-err:CXER0100 (math.md §5 has
	// no options-error row), never ignored.
	if e := opts_refuse_unknown('[\$math:div-decimal]', 'cx-err:CXER0100', args[2], math_div_ctx_keys) {
		return e
	}
	a := atomize_exact_num(args[0]) or {
		return mk_err('cx-err:CXER3002', 'div-decimal: operands must be exact-family (decimal/bigint/int) — [cast] is the only decimal-float bridge (L44)')
	}
	b := atomize_exact_num(args[1]) or {
		return mk_err('cx-err:CXER3002', 'div-decimal: operands must be exact-family (decimal/bigint/int) — [cast] is the only decimal-float bridge (L44)')
	}
	ai := cx.cx_exact_num_image(a) or { '0' }
	bi := cx.cx_exact_num_image(b) or { '0' }
	mut scale := -1
	mut has_scale := false
	if sn := math_ctx_get(args[2], 'scale') {
		has_scale = true
		if v := scalar_int(sn) {
			scale = int(v)
		}
	}
	mut precision := -1
	mut has_precision := false
	if pn := math_ctx_get(args[2], 'precision') {
		has_precision = true
		if v := scalar_int(pn) {
			precision = int(v)
		}
	}
	mut mode := ''
	if mn := math_ctx_get(args[2], 'mode') {
		if mn.is_scalar_node() {
			mode = cx.scalar_value_str_public(mn.scalar_value())
		}
	}
	if has_scale && has_precision {
		return mk_err('cx-err:CXER0108', 'E_ARG: div-decimal — the rounding context names scale= (digits after the point) or precision= (significant digits), not both')
	}
	// REFUTE-1 on the union: the digit count is bounded, as pow's result is
	// (2^20 bits, ~315 653 digits) — an unbounded scale ran for minutes.
	for key in ['scale', 'precision'] {
		if dn := math_ctx_get(args[2], key) {
			if v := scalar_int(dn) {
				if v > math_div_digits_max {
					return mk_err('cx-err:CXER0108', 'E_ARG: div-decimal — ${key}= ${v} is past the ${math_div_digits_max}-digit bound of an exact division')
				}
			}
		}
	}
	if mode == '' || (!has_scale && !has_precision) || (has_scale && scale < 0)
		|| (has_precision && precision < 1) {
		return mk_err('cx-err:CXER0108', 'E_ARG: div-decimal — the rounding context needs scale= (>= 0, digits after the point) or precision= (>= 1, significant digits), and mode= (:half-up | :half-even | :down | :up)')
	}
	q := if has_scale {
		cx.cx_exact_div_ctx(ai, bi, scale, mode) or {
			if err.msg().contains('zero') {
				return mk_err('cx-err:CXER0101', 'division by zero')
			}
			return mk_err('cx-err:CXER3002', 'div-decimal: ${err.msg()}')
		}
	} else {
		math_div_decimal_sig(ai, bi, precision, mode) or {
			if err.msg().contains('zero') {
				return mk_err('cx-err:CXER0101', 'division by zero')
			}
			return mk_err('cx-err:CXER3002', 'div-decimal: ${err.msg()}')
		}
	}
	return cx.mk_scalar(.decimal_type, cx.sv_string(q))
}

// math_div_digits_max bounds a div-decimal scale= / precision= (REFUTE-1).
const math_div_digits_max = i64(100000)

// math_div_ctx_keys: the div-decimal rounding context's closed key set.
const math_div_ctx_keys = ['scale', 'precision', 'mode']

// math_div_decimal_sig rounds the exact quotient a/b to `prec` SIGNIFICANT
// digits (GAPS-1, #1810 §16): with e the decimal exponent of the quotient
// (10^(e-1) <= |a/b| < 10^e), that is rounding at scale prec - e — after the
// point when positive (1/30000 at 2 → 0.000033), at a power of ten before it
// when negative (12345/7 at 2 → 1800). A rounding that carries up to 10^e has
// gained a digit and is re-rounded one place coarser (9.996 at 3 → 10.0).
fn math_div_decimal_sig(ai string, bi string, prec int, mode string) !string {
	abs_a := cx.cx_exact_abs(ai)
	abs_b := cx.cx_exact_abs(bi)
	ip := cx.cx_exact_div_ctx(abs_a, abs_b, 0, ':down')!
	if cx.cx_exact_num_cmp(abs_a, '0') == 0 {
		return '0'
	}
	mut e := 0
	if cx.cx_exact_num_cmp(ip, '0') != 0 {
		e = ip.len
	} else {
		// |a| >= 10^-(its scale) and |b| < 10^(its digit count), so the first
		// nonzero fractional digit stands within len(a) + len(b) places.
		limit := abs_a.len + abs_b.len + 2
		for s := 1; s <= limit; s++ {
			q := cx.cx_exact_div_ctx(abs_a, abs_b, s, ':down')!
			if cx.cx_exact_num_cmp(q, '0') != 0 {
				e = 1 - s
				break
			}
		}
	}
	mut scale := prec - e
	r := math_div_round_at(ai, bi, scale, mode)!
	if cx.cx_exact_num_cmp(cx.cx_exact_abs(r), math_pow10_image(e)) >= 0 {
		scale--
		return math_div_round_at(ai, bi, scale, mode)!
	}
	return r
}

// math_div_round_at rounds a/b at `scale` digits after the point; a negative
// scale rounds at the 10^-scale place (the quotient by b·10^k rounded to an
// integer, scaled back up).
fn math_div_round_at(ai string, bi string, scale int, mode string) !string {
	if scale >= 0 {
		return cx.cx_exact_div_ctx(ai, bi, scale, mode)!
	}
	pk := '1' + '0'.repeat(-scale)
	q := cx.cx_exact_div_ctx(ai, cx.cx_exact_mul(bi, pk), 0, mode)!
	return cx.cx_exact_mul(q, pk)
}

// math_pow10_image is the decimal image of 10^e.
fn math_pow10_image(e int) string {
	if e >= 0 {
		return '1' + '0'.repeat(e)
	}
	return '0.' + '0'.repeat(-e - 1) + '1'
}

// math_ctx_get reads one `{…}` rounding-context entry.
fn math_ctx_get(m cx.Node, key string) ?cx.Node {
	return m.map_get(key)
}

// ── cx-private#1818 §24–§31 (RULED: GAPS-1) — the exact lanes and new verbs ──
//
// math_g2_lane answers the verbs whose exact-kind lane, or whose existence,
// the TheAlgorithms letter (#1818) asks for: the statistical mean / median
// over decimals and bigints (§24), and the verbs below it. It answers none
// for every call it does not take, so the float lanes and the §4.4 refusal
// further down stay exactly as they were for everything else. It is called
// BEFORE that refusal, as div-decimal and floor-div are carved out before it.
fn math_g2_lane(name string, args []cx.Node) ?cx.Node {
	match name {
		'math-round-to' {
			return math_g2_round_to(args)
		}
		'math-is-nan', 'math-is-infinite', 'math-is-finite', 'math-is-integer', 'math-is-positive',
		'math-is-negative', 'math-is-zero' {
			// §26 (gap-245): a decimal or a bigint is always finite, never
			// NaN, and plainly zero, positive, negative or whole — answered
			// exactly, as math:sign answers it (MEXA-1), never through the
			// lossy float cast the refusal used to advise.
			if args.len != 1 || !math_has_exact_kind(args[0]) {
				return none
			}
			sn := atomize_exact_num(args[0]) or { return none }
			img := cx.cx_exact_num_image(sn) or { return none }
			sign := cx.cx_exact_num_cmp(img, '0')
			return math_bool(match name {
				'math-is-nan', 'math-is-infinite' { false }
				'math-is-finite' { true }
				'math-is-integer' { cx.cx_exact_num_cmp(cx.cx_exact_mod(img, '1') or { '1' }, '0') == 0 }
				'math-is-positive' { sign > 0 }
				'math-is-negative' { sign < 0 }
				else { sign == 0 }
			})
		}
		'math-mode', 'math-multimode' {
			if args.len != 1 {
				return none
			}
			return math_g2_mode_any(name, math_items(args[0]))
		}
		'math-sqrt-decimal' {
			return math_g2_sqrt_decimal(args)
		}
		'math-hypot' {
			return math_g2_hypot(args)
		}
		'math-is-close' {
			return math_g2_is_close(args)
		}
		'math-round-sig' {
			return math_g2_round_sig(args)
		}
		'math-mean', 'math-median' {
			if args.len != 1 || !math_has_exact_kind(args[0]) {
				return none
			}
			return math_g2_exact_mean_median(name, math_items(args[0]))
		}
		else {
			return none
		}
	}
}

// math_g2_mode reads a `{mode: …}` option (the div-decimal rounding modes);
// `dflt` when the option map does not name one.
fn math_g2_mode(opts cx.Node, dflt string) string {
	if opts.is_map_node() {
		if mn := opts.map_get('mode') {
			if mn.is_scalar_node() {
				return cx.scalar_value_str_public(mn.scalar_value())
			}
		}
	}
	return dflt
}

// math_g2_opts_named reports whether an options argument names any key.
fn math_g2_opts_named(args []cx.Node, at int) bool {
	if args.len <= at {
		return false
	}
	o := args[at]
	if o.is_map_node() {
		return o.map_entries().len > 0
	}
	return true
}

// math_g2_round_to — §25 (gap-244): round-to over the exact kinds. A decimal
// rounds exactly at `places` (a negative count rounds at a power of ten) and
// stays a decimal; an int or a bigint stays its kind — unchanged at places
// >= 0, rounded to a power of ten below it. The mode is the float lane's
// half-away-from-zero (`:half-up`, magnitude-wise) unless `{mode: …}` names
// one of the div-decimal modes. A float with no options is the float lane's
// (none here); a float WITH a mode rounds its exact binary value under that
// mode and answers the nearest float.
fn math_g2_round_to(args []cx.Node) ?cx.Node {
	if args.len < 2 || args.len > 3 {
		return none
	}
	if args.len == 3 {
		if e := opts_refuse_unknown('[\$math:round-to]', 'cx-err:CXER0100', args[2], ['mode']) {
			return e
		}
	}
	opts := if args.len == 3 { args[2] } else { cx.mk_null() }
	x := meta_unwrap(args[0])
	places := scalar_int(meta_unwrap(args[1])) or { return none }
	if places > math_div_digits_max || places < -math_div_digits_max {
		return mk_err('cx-err:CXER0108', 'E_ARG: round-to — places ${places} is past the ${math_div_digits_max}-digit bound of an exact rounding')
	}
	mode := math_g2_mode(opts, 'half-up')
	if x.is_scalar_node() && x.scalar_value().kind() == .float_kind {
		if !math_g2_opts_named(args, 2) {
			return none
		}
		fv := x.scalar_value().float_value()
		if math.is_nan(fv) || math.is_inf(fv, 0) {
			return x
		}
		r := math_div_round_at(float_exact_image(fv), '1', int(places), mode) or {
			return mk_err('cx-err:CXER3002', 'round-to: ${err.msg()}')
		}
		return math_float(strconv.atof64(r) or { fv })
	}
	sn := atomize_exact_num(x) or { return none }
	img := cx.cx_exact_num_image(sn) or { return none }
	r := math_div_round_at(img, '1', int(places), mode) or {
		return mk_err('cx-err:CXER3002', 'round-to: ${err.msg()}')
	}
	if sn.data_type == cx.ScalarType.decimal_type {
		return cx.mk_scalar(.decimal_type, cx.sv_string(r))
	}
	if places >= 0 {
		return x
	}
	if sn.data_type == cx.ScalarType.bigint_type {
		return cx.mk_scalar(.bigint_type, cx.sv_string(r))
	}
	return exact_int_or_bigint(r)
}

// math_g2_mode_any — §27 (gap-246): mode / multimode over members of any
// kind (Python's statistics.multimode over strings). A sequence of ints and
// floats only keeps the numeric lane (none here); otherwise members are
// tallied under `=` (nodes_equal), the most frequent kept, ordered ascending
// by the [$sort] arrangement — multimode answers them all, mode the least,
// the numeric lane's "smallest tied value" rule extended to every kind.
fn math_g2_mode_any(name string, raw []cx.Node) ?cx.Node {
	mut items := []cx.Node{cap: raw.len}
	mut all_num := true
	for r in raw {
		it := minmax_atomize(r)
		if is_err_value(it) {
			return it
		}
		if !(it.is_scalar_node() && it.scalar_value().kind() in [.int_kind, .float_kind]
			&& it.scalar_kind() != cx.ScalarType.decimal_type
			&& it.scalar_kind() != cx.ScalarType.bigint_type) {
			all_num = false
		}
		items << it
	}
	if all_num || items.len == 0 {
		return none
	}
	mut distinct := []cx.Node{}
	mut counts := []int{}
	for it in items {
		mut hit := -1
		for i, d in distinct {
			if nodes_equal(d, it) {
				hit = i
				break
			}
		}
		if hit < 0 {
			distinct << it
			counts << 1
		} else {
			counts[hit]++
		}
	}
	mut best := 0
	for c in counts {
		if c > best {
			best = c
		}
	}
	mut modes := []cx.Node{}
	for i, d in distinct {
		if counts[i] == best {
			modes << d
		}
	}
	modes.sort_with_compare(fn (a &cx.Node, b &cx.Node) int {
		return sort_value_cmp(*a, *b)
	})
	if name == 'math-mode' {
		return modes[0]
	}
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: modes
	})
}

// math_g2_sqrt_decimal — §28 (gap-247): the square root of an exact operand
// (int / bigint / decimal) under the div-decimal rounding context (math.md
// §3.1; #1810 §16): `{scale: N mode: …}` rounds to N digits after the point,
// `{precision: N mode: …}` to N significant digits, the key set closed and
// bounded as div-decimal's is. The root is computed over big integers —
// floor(sqrt(x·10^(2(scale+1)))) with a sticky bit for the digits below it —
// so every mode rounds the EXACT root (Python's Decimal.sqrt under a context).
fn math_g2_sqrt_decimal(args []cx.Node) cx.Node {
	if args.len != 2 {
		return mk_err('cx-err:CXER0108', 'E_ARG: sqrt-decimal expects (x, {scale: N mode: :half-up|:half-even|:down|:up}) — or {precision: N mode: …} for N significant digits')
	}
	if e := opts_refuse_unknown('[\$math:sqrt-decimal]', 'cx-err:CXER0100', args[1], math_div_ctx_keys) {
		return e
	}
	sn := atomize_exact_num(args[0]) or {
		return mk_err('cx-err:CXER3002', 'sqrt-decimal: the operand must be exact-family (decimal/bigint/int) — [cast] is the only decimal-float bridge (L44)')
	}
	img := cx.cx_exact_num_image(sn) or { '0' }
	mut scale := -1
	mut has_scale := false
	mut precision := -1
	mut has_precision := false
	if v := math_ctx_get(args[1], 'scale') {
		has_scale = true
		scale = int(scalar_int(v) or { -1 })
	}
	if v := math_ctx_get(args[1], 'precision') {
		has_precision = true
		precision = int(scalar_int(v) or { -1 })
	}
	mode := math_g2_mode(args[1], '')
	if has_scale && has_precision {
		return mk_err('cx-err:CXER0108', 'E_ARG: sqrt-decimal — the rounding context names scale= (digits after the point) or precision= (significant digits), not both')
	}
	if scale > math_div_digits_max || precision > math_div_digits_max {
		return mk_err('cx-err:CXER0108', 'E_ARG: sqrt-decimal — the digit count is past the ${math_div_digits_max}-digit bound of an exact root')
	}
	if mode == '' || (!has_scale && !has_precision) || (has_scale && scale < 0)
		|| (has_precision && precision < 1) {
		return mk_err('cx-err:CXER0108', 'E_ARG: sqrt-decimal — the rounding context needs scale= (>= 0, digits after the point) or precision= (>= 1, significant digits), and mode= (:half-up | :half-even | :down | :up)')
	}
	if cx.cx_exact_num_cmp(img, '0') < 0 {
		return mk_err('cx-err:CXER3002', 'sqrt-decimal: a negative operand has no real square root')
	}
	mut digits := img.replace('.', '')
	frac := if img.contains('.') { img.all_after('.').len } else { 0 }
	digits = digits.trim_left('0')
	if digits == '' {
		return cx.mk_scalar(.decimal_type, cx.sv_string(if has_scale && scale > 0 {
			'0.' + '0'.repeat(scale)
		} else {
			'0'
		}))
	}
	mut sc := scale
	if has_precision {
		// e: the decimal exponent of the root, 10^(e-1) <= sqrt(x) < 10^e,
		// read off a coarse root (:down) at enough places to reach its first
		// nonzero digit.
		probe := math_g2_isqrt_at(digits, frac, frac / 2 + 2, ':down') or {
			return mk_err('cx-err:CXER3002', 'sqrt-decimal: ${err.msg()}')
		}
		ip := probe.all_before('.')
		mut e := 0
		if ip.trim_left('0') != '' {
			e = ip.trim_left('0').len
		} else {
			fp := probe.all_after('.')
			e = -(fp.len - fp.trim_left('0').len)
		}
		sc = precision - e
	}
	mut r := math_g2_isqrt_at(digits, frac, sc, mode) or {
		return mk_err('cx-err:CXER3002', 'sqrt-decimal: ${err.msg()}')
	}
	mut sd := r.replace('.', '').trim_left('0').len
	if sc < 0 {
		sd -= -sc
	}
	if has_precision && sd > precision {
		// a carry to the next power of ten gained a digit (9.99… → 10.0):
		// re-round one place coarser, as div-decimal's precision does.
		r = math_g2_isqrt_at(digits, frac, sc - 1, mode) or {
			return mk_err('cx-err:CXER3002', 'sqrt-decimal: ${err.msg()}')
		}
	}
	return cx.mk_scalar(.decimal_type, cx.sv_string(r))
}

// math_g2_isqrt_at answers sqrt(D·10^-frac) rounded at `sc` digits after the
// point (a negative sc rounds at a power of ten) under `mode`, as an image.
fn math_g2_isqrt_at(digits string, frac int, sc int, mode string) !string {
	d := big.integer_from_string(digits)!
	ten := big.integer_from_int(10)
	p := 2 * (sc + 1) - frac
	mut y := d
	mut dropped := false
	if p >= 0 {
		y = d * ten.pow(u32(p))
	} else {
		q0, r0 := d.div_mod(ten.pow(u32(-p)))
		y = q0
		dropped = r0.signum != 0
	}
	q := y.isqrt()
	sticky := dropped || (y - q * q).signum != 0
	body0, rdi := q.div_mod(ten)
	mut body := body0
	rd := rdi.int()
	_, two_r := body.div_mod(big.integer_from_int(2))
	odd := two_r.signum != 0
	mut round_up := false
	match mode.trim_left(':') {
		'down' { round_up = false }
		'up' { round_up = rd > 0 || sticky }
		'half-up' { round_up = rd >= 5 }
		'half-even' { round_up = rd > 5 || (rd == 5 && (sticky || odd)) }
		else { return error('rounding context: unknown mode `${mode}` (:half-up | :half-even | :down | :up)') }
	}
	if round_up {
		body = body + big.integer_from_int(1)
	}
	mut bs := body.str()
	if sc > 0 {
		if bs.len <= sc {
			bs = '0'.repeat(sc - bs.len + 1) + bs
		}
		return bs[..bs.len - sc] + '.' + bs[bs.len - sc..]
	}
	if sc < 0 && bs != '0' {
		return bs + '0'.repeat(-sc)
	}
	return bs
}

// math_g2_hypot — §29 (gap-248): the Euclidean length of two or more
// coordinates (Python's math.hypot) without overflow or underflow in the
// squares: every coordinate is scaled by the same power of two (exact) so
// the largest lies in [0.5, 1), the squares summed, the root taken and the
// scale restored. An infinite coordinate answers +inf, as math.hypot does;
// an exact-kind coordinate keeps the §4.4 refusal (decimal / bigint).
fn math_g2_hypot(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return none
	}
	mut raw := []cx.Node{}
	raw << args[0]
	raw << args[1]
	if args.len > 2 {
		raw << math_items(args[2])
	}
	mut xs := []f64{cap: raw.len}
	for r in raw {
		x := meta_unwrap(r)
		if math_has_exact_kind(x) {
			return mk_err('cx-err:CXER3002',
				'math-hypot: not defined over the exact kinds (decimal/bigint) — [cast … :float] first (math.md §4.4)')
		}
		xs << math.abs(math_arg_f64(x) or { return none })
	}
	mut big_x := 0.0
	for x in xs {
		if math.is_inf(x, 0) {
			return math_float(math.inf(1))
		}
		if x > big_x {
			big_x = x
		}
	}
	if big_x == 0.0 {
		return math_float(0.0)
	}
	_, k := math.frexp(big_x)
	// The squares are summed EXACTLY enough to round once: each y*y as a
	// double-double (Dekker's product over a Veltkamp split), the parts
	// accumulated with Neumaier's compensation, then the root corrected by
	// one Newton step against the residual s - h*h — CPython's vector_norm
	// shape, so hypot(3e-300, 4e-300) is 5e-300, not one ulp off (gap-248's
	// case, red on the wave-2 union).
	mut s := 0.0
	mut comp := 0.0
	for x in xs {
		y := math.ldexp(x, -k)
		p, e := math_two_square(y)
		t := s + p
		if math.abs(s) >= math.abs(p) {
			comp += (s - t) + p
		} else {
			comp += (p - t) + s
		}
		s = t
		comp += e
	}
	total := s + comp
	mut h := math.sqrt(total)
	if h > 0.0 {
		hh, hl := math_two_square(h)
		r := ((s - hh) - hl) + comp
		h += r / (2.0 * h)
	}
	return math_float(math.ldexp(h, k))
}

// math_two_square answers y*y as the pair (p, e) with p + e == y*y exactly
// (Dekker's product over Veltkamp's split; |y| < 2^996).
fn math_two_square(y f64) (f64, f64) {
	p := y * y
	c := 134217729.0 * y
	hi := c - (c - y)
	lo := y - hi
	e := ((hi * hi - p) + 2.0 * hi * lo) + lo * lo
	return p, e
}

// math_g2_tol reads one tolerance option as a float (an int, float or
// decimal number), `dflt` when absent; none for a non-number.
fn math_g2_tol(opts cx.Node, key string, dflt f64) ?f64 {
	if !opts.is_map_node() {
		return dflt
	}
	v := opts.map_get(key) or { return dflt }
	if sn := atomize_exact_num(v) {
		if sn.data_type == cx.ScalarType.decimal_type || sn.data_type == cx.ScalarType.bigint_type {
			img := cx.cx_exact_num_image(sn) or { return none }
			return strconv.atof64(img) or { return none }
		}
	}
	if v.is_scalar_node() {
		sv := v.scalar_value()
		match sv.kind() {
			.float_kind { return sv.float_value() }
			.int_kind { return f64(sv.int_value()) }
			else {}
		}
	}
	return none
}

// math_g2_is_close — §30 (gap-249): Python's math.isclose — a and b are
// close when |a − b| <= max(rel-tol · max(|a|, |b|), abs-tol), with
// rel-tol 1e-9 and abs-tol 0 unless the options map names them (its key set
// closed; a negative tolerance refuses CXER0108, as isclose raises). Equal
// values (equal infinities included) are close; an infinity is close to
// nothing else, NaN to nothing.
fn math_g2_is_close(args []cx.Node) ?cx.Node {
	if args.len < 2 || args.len > 3 {
		return none
	}
	opts := if args.len == 3 { args[2] } else { cx.mk_null() }
	if args.len == 3 {
		if e := opts_refuse_unknown('[\$math:is-close]', 'cx-err:CXER0100', args[2], ['rel-tol', 'abs-tol']) {
			return e
		}
	}
	for arg in args[..2] {
		if math_has_exact_kind(arg) {
			return mk_err('cx-err:CXER3002',
				'math-is-close: not defined over the exact kinds (decimal/bigint) — compare them with = exactly, or [cast … :float] first (math.md §4.4)')
		}
	}
	a := math_arg_f64(meta_unwrap(args[0])) or { return none }
	b := math_arg_f64(meta_unwrap(args[1])) or { return none }
	rel := math_g2_tol(opts, 'rel-tol', 1e-9) or {
		return mk_err('cx-err:CXER0108', 'E_ARG: is-close — rel-tol must be a number')
	}
	abs_tol := math_g2_tol(opts, 'abs-tol', 0.0) or {
		return mk_err('cx-err:CXER0108', 'E_ARG: is-close — abs-tol must be a number')
	}
	if rel < 0 || abs_tol < 0 {
		return mk_err('cx-err:CXER0108', 'E_ARG: is-close — a tolerance must not be negative')
	}
	if a == b {
		return math_bool(true)
	}
	if math.is_inf(a, 0) || math.is_inf(b, 0) || math.is_nan(a) || math.is_nan(b) {
		return math_bool(false)
	}
	diff := math.abs(a - b)
	return math_bool(diff <= math.max(rel * math.max(math.abs(a), math.abs(b)), abs_tol))
}

// math_g2_round_sig — §31 (gap-250): round to N significant figures,
// keeping the kind (Python's float(f"{x:.{N-1}e}")): the exact value — a
// float's exact binary expansion — is rounded at its own decimal exponent
// by div-decimal's significant-digit rounding (a carry to the next power of
// ten re-rounds one place coarser, so 9.996 at 3 is 10.0), half away from
// zero as round-to unless `{mode: …}` names a div-decimal mode; a float
// answers the nearest float, a decimal a decimal, an int or bigint its kind.
fn math_g2_round_sig(args []cx.Node) ?cx.Node {
	if args.len < 2 || args.len > 3 {
		return none
	}
	if args.len == 3 {
		if e := opts_refuse_unknown('[\$math:round-sig]', 'cx-err:CXER0100', args[2], ['mode']) {
			return e
		}
	}
	opts := if args.len == 3 { args[2] } else { cx.mk_null() }
	x := meta_unwrap(args[0])
	n := scalar_int(meta_unwrap(args[1])) or { return none }
	if n < 1 || n > math_div_digits_max {
		return mk_err('cx-err:CXER0108', 'E_ARG: round-sig — the figure count must be between 1 and ${math_div_digits_max}, got ${n}')
	}
	mode := math_g2_mode(opts, 'half-up')
	if x.is_scalar_node() && x.scalar_node().data_type != cx.ScalarType.decimal_type
		&& x.scalar_node().data_type != cx.ScalarType.bigint_type
		&& x.scalar_value().kind() == .float_kind {
		fv := x.scalar_value().float_value()
		if fv == 0.0 || math.is_nan(fv) || math.is_inf(fv, 0) {
			return x
		}
		r := math_div_decimal_sig(float_exact_image(fv), '1', int(n), mode) or {
			return mk_err('cx-err:CXER3002', 'round-sig: ${err.msg()}')
		}
		return math_float(strconv.atof64(r) or { fv })
	}
	sn := atomize_exact_num(x) or { return none }
	img := cx.cx_exact_num_image(sn) or { return none }
	if cx.cx_exact_num_cmp(img, '0') == 0 {
		return x
	}
	r := math_div_decimal_sig(img, '1', int(n), mode) or {
		return mk_err('cx-err:CXER3002', 'round-sig: ${err.msg()}')
	}
	if sn.data_type == cx.ScalarType.decimal_type {
		return cx.mk_scalar(.decimal_type, cx.sv_string(r))
	}
	if sn.data_type == cx.ScalarType.bigint_type {
		return cx.mk_scalar(.bigint_type, cx.sv_string(r))
	}
	return exact_int_or_bigint(r)
}

// math_g2_exact_imgs reads every item as an exact-family scalar (int /
// bigint / decimal) — a float or a non-number among them is the L44 mix,
// refused as the exact verbs refuse it (CXER0100). `any_dec` reports a
// decimal member, which makes a computed answer a decimal.
fn math_g2_exact_imgs(name string, items []cx.Node) !([]string, bool) {
	mut imgs := []string{cap: items.len}
	mut any_dec := false
	for it in items {
		sn := atomize_exact_num(it) or { return error(name) }
		if sn.data_type == cx.ScalarType.decimal_type {
			any_dec = true
		}
		imgs << cx.cx_exact_num_image(sn) or { return error(name) }
	}
	return imgs, any_dec
}

// math_g2_exact_mean_median — §24 (gap-243): the exact mean is the exact sum
// divided by the count, the division `$avg` makes, so a non-terminating mean
// refuses by name exactly as `$avg` does (CO-17); the median of an odd count
// is the middle member itself (its own kind), of an even count the exact
// half-sum of the middle two (a division by 2 always terminates).
fn math_g2_exact_mean_median(name string, items []cx.Node) cx.Node {
	verb := if name == 'math-mean' { 'mean' } else { 'median' }
	if items.len == 0 {
		return mk_err(math_err_empty, 'E_MATH_EMPTY_SEQUENCE: ${verb} of empty sequence')
	}
	imgs, any_dec := math_g2_exact_imgs(name, items) or { return math_exact_mix_err(name) }
	if name == 'math-mean' {
		mut total := '0'
		for img in imgs {
			total = cx.cx_exact_add(total, img)
		}
		q := cx.cx_exact_div(total, imgs.len.str()) or {
			return exact_div_err('\$math:mean', err)
		}
		return agg_exact_node(q, any_dec)
	}
	mut order := []int{len: imgs.len, init: index}
	// the comparing closure is released after the sort (fn_release, cx-core-code#330)
	order_cmp := fn [imgs] (a &int, b &int) int {
		return cx.cx_exact_num_cmp(imgs[*a], imgs[*b])
	}
	order.sort_with_compare(order_cmp)
	fn_release(voidptr(order_cmp))
	n := imgs.len
	if n % 2 == 1 {
		return meta_unwrap(items[order[n / 2]])
	}
	half := cx.cx_exact_div(cx.cx_exact_add(imgs[order[n / 2 - 1]], imgs[order[n / 2]]), '2') or {
		return exact_div_err('\$math:median', err)
	}
	return agg_exact_node(half, any_dec)
}

fn math_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	// cx-core-code#383: every name math answers is `math-…` (the complex
	// verbs, the carved-out exact verbs, math_g2_lane and the arms below), and
	// this dispatcher sits first in the chain, so any other name — every
	// format / time / strings call — paid its run of string compares before
	// the module that owns it was asked (114 of 4,557 samples of a pure-cx
	// validation pass, store#150)
	if !name.starts_with('math-') {
		return none
	}
	// cx-core-code#184: the complex numbers (stdlib_math_complex.v), before
	// the exact-family refusal (a complex is an element, never exact)
	if name in math_complex_verbs {
		return math_complex_builtin(name, args)
	}
	// the rounding-context division (stream 11 §5, L44 — #683): the ONE
	// exact-kind math verb, carved out BEFORE the exact-family refusal
	// below (it exists precisely to take decimals).
	if name == 'math-div-decimal' {
		return math_div_decimal(args)
	}
	// the floored integer division and modulo (RULED: GAPS-1; cx-private#1809
	// §12): exact over int AND bigint, so carved out before the exact-family
	// refusal below exactly as div-decimal is.
	if name == 'math-floor-div' || name == 'math-floor-mod' {
		return math_floor_divmod(name, args)
	}
	// GAPS-2 (cx-private#1818 §3): sum / product over an exact-family member
	// (bigint / decimal) fold EXACTLY, as the core heads' exact lane does —
	// the route past int64 the int fold now refuses into. Carved out before
	// the exact-family refusal below.
	// GAPS-2 (cx-private#1818 §20): the modular power, exact over int and
	// bigint, carved out before the exact-family refusal below.
	if name == 'math-pow-mod' {
		return math_pow_mod(args)
	}
	// cx-private#1843 §5: factorial takes an INTEGER — an int, a bigint, or a
	// float / decimal whose value is integral. A fraction refuses by name,
	// the domain error naming the integer the verb needs (3.7 used to
	// truncate to 3! = 6 at exit 0; 2.5 answered the exact-family refusal,
	// which named bigint as unsupported and advised the float cast that
	// then truncated).
	if name == 'math-factorial' && args.len == 1 {
		m := meta_unwrap(args[0])
		if m.is_scalar_node() {
			mut frac := ''
			if m.scalar_kind() == cx.ScalarType.decimal_type {
				img := cx.cx_exact_num_image(m.scalar_node()) or { '' }
				if img.contains('.') && img.all_after('.').trim_right('0') != '' {
					frac = img
				} else if img != '' {
					return math_stdlib_builtin('math-factorial', [exact_int_or_bigint(img.all_before('.'))])
				}
			} else if m.scalar_value().is_float() {
				f := m.scalar_value().float_value()
				if math.is_nan(f) || math.is_inf(f, 0) || f != math.trunc(f) {
					frac = cx.scalar_value_str_public(m.scalar_value())
				} else if f < 0 {
					// cx-core-code#86: the refusal names the float given, never
					// the int64 it would saturate to (-1.0e300 read as -2^63)
					return mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: factorial of negative ${cx.scalar_value_str_public(m.scalar_value())}')
				} else if f >= 9.223372036854775807e18 {
					return math_factorial_bound_err(cx.scalar_value_str_public(m.scalar_value()))
				}
			}
			if frac != '' {
				return mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: factorial takes an integer (an int or a bigint, or an integral float or decimal) — ${frac} has a fraction (math.md §3.7)')
			}
		}
	}
	// GAPS-2 (cx-private#1818 §19): factorial takes a bigint n (its value
	// read exactly; the result bound refuses long before n leaves int64).
	if name == 'math-factorial' && args.len == 1 && math_is_bigint_scalar(args[0]) {
		b := math_big_of(args[0]) or { return math_bit_int_err(name, 0) }
		if math_big_is_neg(b) {
			return mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: factorial of negative ${b.str()}')
		}
		if !math_big_fits_i64(b) {
			return math_factorial_bound_err(b.str())
		}
		return math_stdlib_builtin('math-factorial', [cx.mk_int(b.str().i64())])
	}
	if name == 'math-sum' || name == 'math-product' {
		if args.len == 1 && math_has_exact_kind(args[0]) {
			return math_exact_sum_product(name, args[0])
		}
	}
	// GAPS-2 (cx-private#1818 §4, §17): the bit operations answer over a
	// bigint exactly (two's complement, sign-extended without bound, Python's
	// int); carved out before the exact-family refusal below. A decimal
	// operand still refuses there.
	if name in math_bigint_bit_verbs {
		for a in args {
			if math_is_bigint_scalar(a) {
				return math_bigint_bit_verb(name, args)
			}
		}
	}
	// cx-private#1818 §24–§31 (RULED: GAPS-1): the exact lanes of mean,
	// median, round-to, the predicates and mode, and the new verbs (hypot,
	// is-close, sqrt-decimal, round-sig), carved out before the refusal below.
	if r := math_g2_lane(name, args) {
		return r
	}
	// the exact integer square root (RULED: GAPS-1; cx-private#1813 §6):
	// exact over int AND bigint, carved out before the exact-family refusal
	// as floor-div is.
	if name == 'math-isqrt' {
		return math_isqrt(args)
	}
	// cx-private#1843 §15: the integer k-th root, isqrt's rule for any k.
	if name == 'math-iroot' {
		return math_iroot(args)
	}
	// MEXA-1 (#1070): sign / round / truncate / clamp / gcd answer EXACTLY on
	// an exact-family operand, carved out before the refusal below as
	// abs / floor / ceiling / min / max already were (they reach the core
	// heads' exact lane). math.md §4.4 names the ten.
	if name in math_exact_verbs {
		for a in args {
			if math_has_exact_kind(a) {
				return math_exact_verb(name, args)
			}
		}
	}
	// I1 (math.md §4.4 + the 2b flip): an exact-family argument
	// (decimal/bigint) NEVER falls through to "no callable" — every
	// $math: fn REFUSES it with CXER3002 + the cast hint. The
	// decimal↔float bridge is [cast], nothing implicit; exact
	// floor/ceiling/round live on the EVALUATOR builtins (entry 15);
	// the exact module-lane rounding context is `div-decimal` above.
	//
	// CO-14: the refusal reaches INSIDE a sequence argument too. It used to
	// inspect only top-level scalars, so the statistical aggregates — whose
	// argument IS a sequence — never saw an exact operand: `math_arg_f64`
	// matches on the V payload (i64 / f64), a decimal's payload is a
	// `string`, so the item just failed to read and was SKIPPED. The money
	// value did not bridge, it VANISHED — `[$math:sum (19.99, 19.99)]` was
	// `0.0e0`, and `[$math:stddev (19.99, 2.0e0)]` reached `nan`, which
	// code.md's finite-only rule says no CX float may ever be. One
	// discipline over the whole family means the refusal is the same
	// whether the operand arrives as an argument or as an item.
	// cx-private#1821 §2 (gap-278, RULED: GAPS-2): the bit operations are
	// defined over ints alone (math.md §3.5). A float operand used to be
	// truncated toward zero and answered while a bool was refused, and a
	// decimal was told to cast to float — which would then be truncated.
	// Every non-int operand is now the one operand-kind fault ("expects int,
	// got float"), checked BEFORE the exact-kind refusal so a decimal gets the
	// same sentence and no float-cast advice (a bigint took the exact lane above, #1818 §17).
	if name in math_bit_op_names {
		for a in args {
			if !math_arg_is_int(a) {
				note_operand_fault('math', 'math-', 'int', a)
				return none
			}
		}
	}
	if name.starts_with('math-') {
		for a in args {
			if math_has_exact_kind(a) {
				return mk_err('cx-err:CXER3002',
					'${name}: not defined over the exact kinds (decimal/bigint) — [cast … :float] first (math.md §4.4)')
			}
		}
	}
	match name {
		// ── §3.1 basic ───────────────────────────────────────────────
		'math-sign' {
			return math_stdlib_builtin_arm_math_sign(name, args)
		}
		'math-round' {
			return math_stdlib_builtin_arm_math_round(name, args)
		}
		'math-round-half-up' {
			x := math_arg_f64(args[0]) or { return none }
			if g := float_int_guard(x, '\$math:round-half-up') { return g }
			return math_int(math_round_half_up(x))
		}
		'math-round-to' {
			return math_stdlib_builtin_arm_math_round_to(name, args)
		}
		'math-truncate' {
			x := math_arg_f64(args[0]) or { return none }
			if g := float_int_guard(x, '\$math:truncate') { return g }
			return math_int(i64(x)) // V i64() truncates toward zero
		}
		'math-clamp' {
			return math_stdlib_builtin_arm_math_clamp(name, args)
		}

		// ── §3.2 powers, logs ────────────────────────────────────────
		'math-log-base' {
			x := math_arg_f64(args[0]) or { return none }
			base := math_arg_f64(args[1]) or { return none }
			return math_float(math.log(x) / math.log(base))
		}

		// ── §3.3 trigonometry ────────────────────────────────────────
		'math-sin' {
			x := math_arg_f64(args[0]) or { return none }
			return math_float(math.sin(x))
		}
		'math-cos' {
			x := math_arg_f64(args[0]) or { return none }
			return math_float(math.cos(x))
		}
		'math-tan' {
			x := math_arg_f64(args[0]) or { return none }
			return math_float(math.tan(x))
		}
		'math-asin' {
			x := math_arg_f64(args[0]) or { return none }
			return math_float(math.asin(x))
		}
		'math-acos' {
			x := math_arg_f64(args[0]) or { return none }
			return math_float(math.acos(x))
		}
		'math-atan' {
			x := math_arg_f64(args[0]) or { return none }
			return math_float(math.atan(x))
		}
		'math-atan2' {
			y := math_arg_f64(args[0]) or { return none }
			x := math_arg_f64(args[1]) or { return none }
			return math_float(math.atan2(y, x))
		}
		'math-sinh' {
			x := math_arg_f64(args[0]) or { return none }
			return math_float(math.sinh(x))
		}
		'math-cosh' {
			x := math_arg_f64(args[0]) or { return none }
			return math_float(math.cosh(x))
		}
		'math-tanh' {
			x := math_arg_f64(args[0]) or { return none }
			return math_float(math.tanh(x))
		}
		'math-asinh' {
			x := math_arg_f64(args[0]) or { return none }
			return math_float(math.asinh(x))
		}
		'math-acosh' {
			x := math_arg_f64(args[0]) or { return none }
			return math_float(math.acosh(x))
		}
		'math-atanh' {
			x := math_arg_f64(args[0]) or { return none }
			return math_float(math.atanh(x))
		}
		'math-deg-to-rad' {
			deg := math_arg_f64(args[0]) or { return none }
			return math_float(deg * math.pi / 180.0)
		}
		'math-rad-to-deg' {
			rad := math_arg_f64(args[0]) or { return none }
			return math_float(rad * 180.0 / math.pi)
		}

		// ── §3.4 statistical ─────────────────────────────────────────
		'math-sum' {
			return math_stdlib_builtin_arm_math_sum(name, args)
		}
		'math-product' {
			return math_stdlib_builtin_arm_math_product(name, args)
		}
		'math-mean' {
			return math_stdlib_builtin_arm_math_mean(name, args)
		}
		'math-median' {
			return math_stdlib_builtin_arm_math_median(name, args)
		}
		'math-mode' {
			return math_stdlib_builtin_arm_math_mode(name, args)
		}
		'math-multimode' {
			return math_stdlib_builtin_arm_math_multimode(name, args)
		}
		// cx-core-code#204: a float's binary mantissa and exponent (C's and
		// Python's frexp / ldexp): x = m × 2^e with 0.5 <= |m| < 1, and back
		'math-frexp' {
			return math_stdlib_builtin_arm_math_frexp(name, args)
		}
		'math-ldexp' {
			return math_stdlib_builtin_arm_math_ldexp(name, args)
		}
		'math-stddev' {
			return math_stdlib_builtin_arm_math_stddev(name, args)
		}
		'math-variance' {
			return math_stdlib_builtin_arm_math_variance(name, args)
		}
		'math-stddev-pop' {
			return math_stdlib_builtin_arm_math_stddev_pop(name, args)
		}
		'math-variance-pop' {
			return math_stdlib_builtin_arm_math_variance_pop(name, args)
		}
		'math-percentile' {
			return math_stdlib_builtin_arm_math_percentile(name, args)
		}
		'math-quantile' {
			return math_stdlib_builtin_arm_math_quantile(name, args)
		}
		'math-correlation' {
			return math_stdlib_builtin_arm_math_correlation(name, args)
		}
		'math-covariance' {
			return math_stdlib_builtin_arm_math_covariance(name, args)
		}

		// ── §3.5 bit operations ──────────────────────────────────────
		'math-bit-and' {
			a := math_arg_i64(args[0]) or { return none }
			b := math_arg_i64(args[1]) or { return none }
			return math_int(a & b)
		}
		'math-bit-or' {
			a := math_arg_i64(args[0]) or { return none }
			b := math_arg_i64(args[1]) or { return none }
			return math_int(a | b)
		}
		'math-bit-xor' {
			a := math_arg_i64(args[0]) or { return none }
			b := math_arg_i64(args[1]) or { return none }
			return math_int(a ^ b)
		}
		'math-bit-not' {
			x := math_arg_i64(args[0]) or { return none }
			return math_int(~x)
		}
		'math-bit-shift-left' {
			return math_stdlib_builtin_arm_math_bit_shift_left(name, args)
		}
		'math-wrapping-shift-left' {
			return math_stdlib_builtin_arm_math_wrapping_shift_left(name, args)
		}
		'math-bit-shift-right' {
			return math_stdlib_builtin_arm_math_bit_shift_right(name, args)
		}
		'math-popcount' {
			return math_stdlib_builtin_arm_math_popcount(name, args)
		}
		'math-leading-zeros' {
			return math_stdlib_builtin_arm_math_leading_zeros(name, args)
		}
		'math-trailing-zeros' {
			return math_stdlib_builtin_arm_math_trailing_zeros(name, args)
		}

		// ── bit length and the integer log2 (GAPS-2, cx-private#1818 §18) ──
		'math-bit-length', 'math-ilog2' {
			return math_stdlib_builtin_arm_math_bit_length(name, args)
		}

		// ── §3.6 predicates ──────────────────────────────────────────
		'math-is-nan' {
			f := math_arg_f64(args[0]) or { return math_bool(false) }
			return math_bool(math.is_nan(f))
		}
		'math-is-infinite' {
			f := math_arg_f64(args[0]) or { return math_bool(false) }
			return math_bool(math.is_inf(f, 0))
		}
		'math-is-finite' {
			f := math_arg_f64(args[0]) or { return math_bool(false) }
			return math_bool(!math.is_nan(f) && !math.is_inf(f, 0))
		}
		'math-is-integer' {
			return math_stdlib_builtin_arm_math_is_integer(name, args)
		}
		'math-is-positive' {
			f := math_arg_f64(args[0]) or { return math_bool(false) }
			return math_bool(f > 0)
		}
		'math-is-negative' {
			f := math_arg_f64(args[0]) or { return math_bool(false) }
			return math_bool(f < 0)
		}
		'math-is-zero' {
			f := math_arg_f64(args[0]) or { return math_bool(false) }
			return math_bool(f == 0)
		}

		// ── §3.7 number theory ───────────────────────────────────────
		'math-gcd' {
			return math_stdlib_builtin_arm_math_gcd(name, args)
		}
		'math-lcm' {
			return math_stdlib_builtin_arm_math_lcm(name, args)
		}
		'math-is-prime' {
			n := math_arg_i64(args[0]) or { return none }
			return math_bool(math_is_prime(n))
		}
		'math-factorial' {
			return math_stdlib_builtin_arm_math_factorial(name, args)
		}

		// ── §3.8 constants ───────────────────────────────────────────
		'math-pi' {
			return math_float(math.pi)
		}
		'math-e' {
			return math_float(math.e)
		}
		'math-tau' {
			return math_float(2.0 * math.pi)
		}
		'math-golden' {
			return math_float((1.0 + math.sqrt(5.0)) / 2.0)
		}
		'math-infinity' {
			return math_float(math.inf(1))
		}
		'math-nan' {
			return math_float(math.nan())
		}
		'math-epsilon' {
			// IEEE-754 double machine epsilon (2^-52)
			return math_float(2.220446049250313e-16)
		}

		// ── §3.9 explicit modular arithmetic ─────────────────────────
		'math-wrapping-add' {
			a := math_arg_i64(args[0]) or { return none }
			b := math_arg_i64(args[1]) or { return none }
			return math_int(i64(u64(a) + u64(b)))
		}
		'math-wrapping-sub' {
			a := math_arg_i64(args[0]) or { return none }
			b := math_arg_i64(args[1]) or { return none }
			return math_int(i64(u64(a) - u64(b)))
		}
		'math-wrapping-mul' {
			a := math_arg_i64(args[0]) or { return none }
			b := math_arg_i64(args[1]) or { return none }
			return math_int(i64(u64(a) * u64(b)))
		}
		'math-wrapping-pow' {
			return math_stdlib_builtin_arm_math_wrapping_pow(name, args)
		}

		else {
			return none
		}
	}
}

// math-sign: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_sign(name string, args []cx.Node) ?cx.Node {
	if math_arg_is_int(args[0]) {
		v := math_arg_i64(args[0]) or { return none }
		return math_int(if v > 0 { i64(1) } else if v < 0 { i64(-1) } else { i64(0) })
	}
	v := math_arg_f64(args[0]) or { return none }
	return math_int(if v > 0 { i64(1) } else if v < 0 { i64(-1) } else { i64(0) })
}

// math-round: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_round(name string, args []cx.Node) ?cx.Node {
	// banker's rounding (half-to-even) — the spec default.
	x := math_arg_f64(args[0]) or { return none }
	if g := float_int_guard(x, '\$math:round') { return g }
	return math_int(math_round_half_even(x))
}

// math-round-to: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_round_to(name string, args []cx.Node) ?cx.Node {
	x := math_arg_f64(args[0]) or { return none }
	places := math_arg_i64(args[1]) or { return none }
	// half-away-from-zero at the chosen precision (commercial), on
	// the float's EXACT decimal value, read back correctly rounded
	// (GAPS-2, cx-private#1818 §12): scaling by 10^N in floats
	// answered a float one ulp off (3.0030000001e-26 at 29 places
	// was 3.0030000000000003e-26).
	mut out := math_round_to_nearest(x, places)
	// normalize signed negative zero to positive zero so a value
	// rounded down to nought renders `0.0`, not `-0.0` (a tiny
	// negative result of e.g. tan(pi) rounds to -0.0 otherwise).
	// `-0.0 + 0.0` is positive zero per IEEE-754.
	if out == 0.0 {
		out = out + 0.0
	}
	return math_float(out)
}

// math-clamp: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_clamp(name string, args []cx.Node) ?cx.Node {
	x := math_arg_f64(args[0]) or { return none }
	lo := math_arg_f64(args[1]) or { return none }
	hi := math_arg_f64(args[2]) or { return none }
	// the operand it selects, in its own kind (GAPS-2, cx-private#1818
	// §22): below lo → lo, then above hi → hi, as the exact lane
	// selects — clamp(-1.5e0, 0, 1.0e9) is the int 0.
	mut at := 0
	mut r := x
	if r < lo {
		r = lo
		at = 1
	}
	if r > hi {
		at = 2
	}
	return meta_unwrap(args[at])
}

// math-sum: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_sum(name string, args []cx.Node) ?cx.Node {
	items := math_items(args[0])
	// gap-133 (cx-private#1809, RULED: GAPS-1): the empty sum is the int 0,
	// as the builtin [$sum ()] is — the kind of the answer never depends
	// on the input's length.
	if items.len == 0 {
		return math_int(0)
	}
	if math_seq_all_int(args[0]) {
		// checked as `+` and `$sum` are (GAPS-2, cx-private#1818 §3):
		// an int64 overflow refuses CXER3000, never wraps.
		mut s := i64(0)
		for it in items {
			v := math_arg_i64(it) or { return none }
			s = checked_add_i64(s, v) or { return math_fold_overflow_err('math:sum') }
		}
		return math_int(s)
	}
	return math_float(math_sum_f(math_seq_floats(args[0])))
}

// math-product: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_product(name string, args []cx.Node) ?cx.Node {
	items := math_items(args[0])
	// gap-133: the empty product is the int 1.
	if items.len == 0 {
		return math_int(1)
	}
	if math_seq_all_int(args[0]) {
		// checked as `*` is (GAPS-2, cx-private#1818 §3): 25! refuses
		// CXER3000 instead of answering 7034535277573963776.
		mut p := i64(1)
		for it in items {
			v := math_arg_i64(it) or { return none }
			p = checked_mul_i64(p, v) or { return math_fold_overflow_err('math:product') }
		}
		return math_int(p)
	}
	mut p := 1.0
	for f in math_seq_floats(args[0]) {
		p *= f
	}
	return math_float(p)
}

// math-mean: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_mean(name string, args []cx.Node) ?cx.Node {
	xs := math_seq_floats(args[0])
	if xs.len == 0 {
		return mk_err(math_err_empty, 'E_MATH_EMPTY_SEQUENCE: mean of empty sequence')
	}
	return math_float(math_mean_f(xs))
}

// math-median: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_median(name string, args []cx.Node) ?cx.Node {
	// GAPS-2 (cx-private#1818 §23): an odd count answers the middle
	// MEMBER in its own kind (statistics.median([0]) is the int 0); an
	// even count the float mean of the two middle members.
	mut ms := []MathMedianItem{}
	for it in math_items(args[0]) {
		if f := math_arg_f64(it) {
			ms << MathMedianItem{
				f:    f
				node: it
			}
		}
	}
	if ms.len == 0 {
		return mk_err(math_err_empty, 'E_MATH_EMPTY_SEQUENCE: median of empty sequence')
	}
	ms.sort(a.f < b.f)
	n := ms.len
	if n % 2 == 1 {
		return meta_unwrap(ms[n / 2].node)
	}
	return math_float((ms[n / 2 - 1].f + ms[n / 2].f) / 2.0)
}

// math-mode: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_mode(name string, args []cx.Node) ?cx.Node {
	items := math_items(args[0])
	if items.len == 0 {
		return mk_err(math_err_empty, 'E_MATH_EMPTY_SEQUENCE: mode of empty sequence')
	}
	modes := math_modes(args[0]) or { return none }
	// smallest tied value (modes already sorted ascending)
	all_int := math_seq_all_int(args[0])
	if all_int {
		return math_int(i64(modes[0]))
	}
	return math_float(modes[0])
}

// math-multimode: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_multimode(name string, args []cx.Node) ?cx.Node {
	items := math_items(args[0])
	if items.len == 0 {
		return mk_err(math_err_empty, 'E_MATH_EMPTY_SEQUENCE: multimode of empty sequence')
	}
	modes := math_modes(args[0]) or { return none }
	all_int := math_seq_all_int(args[0])
	mut out := []cx.Node{}
	for m in modes {
		if all_int {
			out << math_int(i64(m))
		} else {
			out << math_float(m)
		}
	}
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: out
	})
}

// math-frexp: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_frexp(name string, args []cx.Node) ?cx.Node {
	if args.len != 1 {
		return none
	}
	x := math_arg_f64(args[0]) or { return none }
	m, e := math.frexp(x)
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: [math_float(m), math_int(i64(e))]
	})
}

// math-ldexp: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_ldexp(name string, args []cx.Node) ?cx.Node {
	if args.len != 2 {
		return none
	}
	m := math_arg_f64(args[0]) or { return none }
	if !math_arg_is_int(args[1]) {
		note_operand_fault('math', 'math-', 'int', args[1])
		return none
	}
	e := math_arg_i64(args[1]) or { return none }
	// past ±100 000 every finite float has over- or underflowed
	ec := if e > 100000 { 100000 } else if e < -100000 { -100000 } else { int(e) }
	return math_float(math.ldexp(m, ec))
}

// math-stddev: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_stddev(name string, args []cx.Node) ?cx.Node {
	xs := math_seq_floats(args[0])
	if xs.len == 0 {
		return mk_err(math_err_empty, 'E_MATH_EMPTY_SEQUENCE: stddev of empty sequence')
	}
	return math_float(math.sqrt(math_variance(xs, true)))
}

// math-variance: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_variance(name string, args []cx.Node) ?cx.Node {
	xs := math_seq_floats(args[0])
	if xs.len == 0 {
		return mk_err(math_err_empty, 'E_MATH_EMPTY_SEQUENCE: variance of empty sequence')
	}
	return math_float(math_variance(xs, true))
}

// math-stddev-pop: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_stddev_pop(name string, args []cx.Node) ?cx.Node {
	xs := math_seq_floats(args[0])
	if xs.len == 0 {
		return mk_err(math_err_empty, 'E_MATH_EMPTY_SEQUENCE: stddev-pop of empty sequence')
	}
	return math_float(math.sqrt(math_variance(xs, false)))
}

// math-variance-pop: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_variance_pop(name string, args []cx.Node) ?cx.Node {
	xs := math_seq_floats(args[0])
	if xs.len == 0 {
		return mk_err(math_err_empty, 'E_MATH_EMPTY_SEQUENCE: variance-pop of empty sequence')
	}
	return math_float(math_variance(xs, false))
}

// math-percentile: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_percentile(name string, args []cx.Node) ?cx.Node {
	xs := math_seq_floats(args[0])
	if xs.len == 0 {
		return mk_err(math_err_empty, 'E_MATH_EMPTY_SEQUENCE: percentile of empty sequence')
	}
	p := math_arg_f64(args[1]) or { return none }
	// Domain guard (§3.4: p in [0,100]). Without this an out-of-range
	// p drives the interpolation rank past the array bounds and the
	// native indexer PANICS the whole interpreter — a pure function
	// must never crash the host. NaN fails every comparison → rejected.
	if !(p >= 0.0 && p <= 100.0) {
		return mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: percentile p=${p} outside [0,100]')
	}
	return math_float(math_percentile(xs, p))
}

// math-quantile: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_quantile(name string, args []cx.Node) ?cx.Node {
	xs := math_seq_floats(args[0])
	if xs.len == 0 {
		return mk_err(math_err_empty, 'E_MATH_EMPTY_SEQUENCE: quantile of empty sequence')
	}
	q := math_arg_f64(args[1]) or { return none }
	if !(q >= 0.0 && q <= 1.0) {
		return mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: quantile q=${q} outside [0,1]')
	}
	return math_float(math_percentile(xs, q * 100.0))
}

// math-correlation: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_correlation(name string, args []cx.Node) ?cx.Node {
	xs := math_seq_floats(args[0])
	ys := math_seq_floats(args[1])
	if xs.len == 0 || ys.len == 0 {
		return mk_err(math_err_empty, 'E_MATH_EMPTY_SEQUENCE: correlation of empty sequence')
	}
	n := if xs.len < ys.len { xs.len } else { ys.len }
	mx := math_mean_f(xs)
	my := math_mean_f(ys)
	mut cov := 0.0
	mut vx := 0.0
	mut vy := 0.0
	for i in 0 .. n {
		dx := xs[i] - mx
		dy := ys[i] - my
		cov += dx * dy
		vx += dx * dx
		vy += dy * dy
	}
	return math_float(cov / math.sqrt(vx * vy))
}

// math-covariance: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_covariance(name string, args []cx.Node) ?cx.Node {
	xs := math_seq_floats(args[0])
	ys := math_seq_floats(args[1])
	if xs.len == 0 || ys.len == 0 {
		return mk_err(math_err_empty, 'E_MATH_EMPTY_SEQUENCE: covariance of empty sequence')
	}
	n := if xs.len < ys.len { xs.len } else { ys.len }
	mx := math_mean_f(xs)
	my := math_mean_f(ys)
	mut cov := 0.0
	for i in 0 .. n {
		cov += (xs[i] - mx) * (ys[i] - my)
	}
	return math_float(cov / f64(n - 1)) // sample (N-1) per §3.4
}

// math-bit-shift-left: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_bit_shift_left(name string, args []cx.Node) ?cx.Node {
	x := math_arg_i64(args[0]) or { return none }
	n := math_arg_i64(args[1]) or { return none }
	if n < 0 {
		return mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: negative shift count ${n}')
	}
	// checked as `*` is (GAPS-2, cx-private#1818 §4): a shift whose
	// result leaves int64 refuses CXER3000 — it dropped the high
	// bits and set the sign bit at exit 0 ([$math:bit-shift-left 1
	// 63] was -9223372036854775808). Zero shifts to zero at any
	// count; wrapping-shift-left is the modular shift.
	if x == 0 {
		return math_int(0)
	}
	if n >= 64 {
		return math_shift_overflow_err(x, n)
	}
	r := x << u64(n)
	if (r >> u64(n)) != x {
		return math_shift_overflow_err(x, n)
	}
	return math_int(r)
}

// math-wrapping-shift-left: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_wrapping_shift_left(name string, args []cx.Node) ?cx.Node {
	// the two's-complement modular shift over int64 (§3.9): the bits
	// shifted past bit 63 are dropped; a count of 64 or more is 0.
	x := math_arg_i64(args[0]) or { return none }
	n := math_arg_i64(args[1]) or { return none }
	if n < 0 {
		return mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: negative shift count ${n}')
	}
	if n >= 64 {
		return math_int(0)
	}
	return math_int(i64(u64(x) << u64(n)))
}

// math-bit-shift-right: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_bit_shift_right(name string, args []cx.Node) ?cx.Node {
	x := math_arg_i64(args[0]) or { return none }
	n := math_arg_i64(args[1]) or { return none }
	if n < 0 {
		return mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: negative shift count ${n}')
	}
	if n >= 64 {
		// arithmetic (sign-extending) saturation (§3.5)
		return math_int(if x < 0 { i64(-1) } else { i64(0) })
	}
	return math_int(x >> u64(n)) // V `>>` on i64 is arithmetic
}

// math-popcount: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_popcount(name string, args []cx.Node) ?cx.Node {
	x := math_arg_i64(args[0]) or { return none }
	mut u := u64(x)
	mut c := 0
	for u != 0 {
		c += int(u & 1)
		u >>= 1
	}
	return math_int(i64(c))
}

// math-leading-zeros: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_leading_zeros(name string, args []cx.Node) ?cx.Node {
	x := math_arg_i64(args[0]) or { return none }
	u := u64(x)
	if u == 0 {
		return math_int(64)
	}
	mut c := 0
	mut mask := u64(1) << 63
	for mask != 0 && (u & mask) == 0 {
		c++
		mask >>= 1
	}
	return math_int(i64(c))
}

// math-trailing-zeros: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_trailing_zeros(name string, args []cx.Node) ?cx.Node {
	x := math_arg_i64(args[0]) or { return none }
	u := u64(x)
	if u == 0 {
		return math_int(64)
	}
	mut c := 0
	mut v := u
	for v & 1 == 0 {
		c++
		v >>= 1
	}
	return math_int(i64(c))
}

// math-bit-length: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_bit_length(name string, args []cx.Node) ?cx.Node {
	if args.len != 1 {
		return none
	}
	if !math_arg_is_int(args[0]) {
		return math_bit_int_err(name, 0)
	}
	x := math_arg_i64(args[0]) or { return none }
	// |x|'s bit count; int64's minimum is 2^63 in magnitude (64 bits).
	bl := if x == math_i64_min {
		64
	} else {
		ux := u64(if x < 0 { -x } else { x })
		mut c := 0
		mut v := ux
		for v != 0 {
			c++
			v >>= 1
		}
		c
	}
	if name == 'math-bit-length' {
		return math_int(i64(bl))
	}
	if x < 1 {
		return mk_err(math_err_domain,
			'E_MATH_DOMAIN_ERROR: \$math:ilog2: the integer log2 is defined for n >= 1 (got ${x})')
	}
	return math_int(i64(bl - 1))
}

// math-is-integer: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_is_integer(name string, args []cx.Node) ?cx.Node {
	// true for int scalars; for float, true when integral & finite
	if math_arg_is_int(args[0]) {
		return math_bool(true)
	}
	f := math_arg_f64(args[0]) or { return math_bool(false) }
	if math.is_nan(f) || math.is_inf(f, 0) {
		return math_bool(false)
	}
	return math_bool(f == math.floor(f))
}

// math-gcd: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_gcd(name string, args []cx.Node) ?cx.Node {
	a := math_arg_i64(args[0]) or { return none }
	b := math_arg_i64(args[1]) or { return none }
	// |i64_min| = 2^63 is unrepresentable in i64, so the abs-value
	// normalization in math_gcd would overflow back to a NEGATIVE
	// gcd. Reject as overflow rather than return a wrong sign.
	if a == math_i64_min || b == math_i64_min {
		return mk_err(math_err_overflow, 'E_MATH_OVERFLOW: gcd operand i64 minimum has no representable absolute value')
	}
	return math_int(math_gcd(a, b))
}

// math-lcm: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_lcm(name string, args []cx.Node) ?cx.Node {
	a := math_arg_i64(args[0]) or { return none }
	b := math_arg_i64(args[1]) or { return none }
	if a == 0 || b == 0 {
		return math_int(0)
	}
	if a == math_i64_min || b == math_i64_min {
		return mk_err(math_err_overflow, 'E_MATH_OVERFLOW: lcm operand i64 minimum has no representable absolute value')
	}
	g := math_gcd(a, b)
	// lcm = (a/g) * b. Detect i64 overflow of the product (the true
	// lcm can exceed int64) and surface it rather than wrap silently.
	aq := a / g
	prod := aq * b
	if aq != 0 && prod / aq != b {
		return mk_err(math_err_overflow, 'E_MATH_OVERFLOW: lcm(${a}, ${b}) exceeds int64')
	}
	r := if prod < 0 { -prod } else { prod }
	if r < 0 {
		return mk_err(math_err_overflow, 'E_MATH_OVERFLOW: lcm(${a}, ${b}) exceeds int64')
	}
	return math_int(r)
}

// math-factorial: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_factorial(name string, args []cx.Node) ?cx.Node {
	n := math_arg_i64(args[0]) or { return none }
	// Negative n is a DOMAIN error, not overflow (math_factorial
	// returns the same none sentinel for both, so disambiguate here).
	if n < 0 {
		return mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: factorial of negative ${n}')
	}
	if r := math_factorial(n) {
		return math_int(r)
	}
	// past 20! the exact factorial grows into a bigint (GAPS-2,
	// cx-private#1818 §19), as Python's math.factorial does.
	return math_big_factorial(n)
}

// math-wrapping-pow: an arm of math_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn math_stdlib_builtin_arm_math_wrapping_pow(name string, args []cx.Node) ?cx.Node {
	base := math_arg_i64(args[0]) or { return none }
	exp := math_arg_i64(args[1]) or { return none }
	mut result := u64(1)
	mut b := u64(base)
	mut e := exp
	for e > 0 {
		if e & 1 == 1 {
			result *= b
		}
		b *= b
		e >>= 1
	}
	return math_int(i64(result))
}

// math_modes returns the values tied at maximum frequency, sorted
// ascending. Float-valued (int items promote); callers re-narrow to int
// when the input is closed over ints.
fn math_modes(n cx.Node) ?[]f64 {
	xs := math_seq_floats(n)
	if xs.len == 0 {
		return none
	}
	// O(n) frequency tally keyed by the f64 bit pattern (the prior code did
	// an O(n) linear scan of the keys list per element → O(n²) on
	// all-distinct input). Signed zeros are merged (−0.0 == 0.0). Map
	// iteration order is unstable, but the final `modes.sort()` makes the
	// result deterministic.
	mut counts := map[u64]int{}
	for x in xs {
		bits := if x == 0.0 { u64(0) } else { math.f64_bits(x) }
		counts[bits]++
	}
	mut max_c := 0
	for _, c in counts {
		if c > max_c {
			max_c = c
		}
	}
	mut modes := []f64{}
	for bits, c in counts {
		if c == max_c {
			modes << math.f64_from_bits(bits)
		}
	}
	modes.sort()
	return modes
}

// ── the exact lane of sign / round / truncate / clamp / gcd (RULED: MEXA-1,
//    #1070; math.md §4.4) ───────────────────────────────────────────────────
//
// Each verb keeps its own §3 rule and computes it in exact base-10 digit
// arithmetic (cx numeric_exact.v) — never through f64:
//   sign      -1 / 0 / 1, an int
//   round     half-to-even (§3.1: round(2.5)=2), the verb's rule on every
//             kind — `round-half-even` is its alias and answers the same
//   truncate  toward zero
//   clamp     the operand it selects, unchanged (`2.50` stays `2.50`), as the
//             core min/max answer the item they select
//   gcd       over the integers: an integral decimal (12.0) is its integer, a
//             fractional one refuses CXER3002 as the verb always refused it
// An integral result is an int when it fits int64 and a bigint otherwise
// (exact_int_or_bigint — the convention floor/ceiling/round/idiv share); a
// bigint passes through round and truncate unchanged, as exact_integral_result
// passes it through floor/ceiling. A float among exact operands is the L44
// mix the core heads refuse, refused here the same way (CXER0100).
const math_exact_verbs = ['math-sign', 'math-round', 'math-truncate', 'math-clamp', 'math-gcd',
	'math-lcm']

fn math_exact_mix_err(name string) cx.Node {
	head := '\$math:' + name.all_after('math-')
	return mk_err('cx-err:CXER0100',
		'${head}: decimal/bigint arithmetic admits only int/bigint/decimal operands — [cast] is the only decimal↔float bridge (L44)')
}

fn math_exact_verb(name string, args []cx.Node) ?cx.Node {
	want := if name == 'math-clamp' {
		3
	} else if name in ['math-gcd', 'math-lcm'] {
		2
	} else {
		1
	}
	if args.len != want {
		return none
	}
	mut sns := []cx.ScalarNode{cap: args.len}
	mut imgs := []string{cap: args.len}
	for a in args {
		sn := atomize_exact_num(a) or { return math_exact_mix_err(name) }
		sns << sn
		imgs << cx.cx_exact_num_image(sn) or { return math_exact_mix_err(name) }
	}
	match name {
		'math-sign' {
			return cx.mk_int(i64(cx.cx_exact_num_cmp(imgs[0], '0')))
		}
		'math-round', 'math-truncate' {
			if sns[0].data_type == cx.ScalarType.bigint_type {
				return cx.mk_scalar_node(sns[0])
			}
			res := if name == 'math-round' {
				cx.cx_exact_div_ctx(imgs[0], '1', 0, 'half-even') or { return none }
			} else {
				cx.cx_exact_idiv(imgs[0], '1') or { return none }
			}
			return exact_int_or_bigint(res)
		}
		'math-clamp' {
			// the float lane's order, exactly: below lo → lo, then above hi → hi.
			mut at := 0
			if cx.cx_exact_num_cmp(imgs[0], imgs[1]) < 0 {
				at = 1
			}
			if cx.cx_exact_num_cmp(imgs[at], imgs[2]) > 0 {
				at = 2
			}
			return meta_unwrap(args[at])
		}
		else {
			// gcd — Euclid over the integer images; lcm (cx-core-code#182) —
			// |a| / gcd * |b|, 0 when either is 0
			verb := name.all_after('math-')
			mut ints := []string{cap: 2}
			for img in imgs {
				frac := cx.cx_exact_mod(img, '1') or { return none }
				if cx.cx_exact_num_cmp(frac, '0') != 0 {
					return mk_err('cx-err:CXER3002',
						'math-${verb}: defined over the integers — a fractional decimal has no ${verb} (math.md §4.4)')
				}
				whole := cx.cx_exact_idiv(img, '1') or { return none }
				ints << cx.cx_exact_abs(whole)
			}
			mut x := ints[0]
			mut y := ints[1]
			for cx.cx_exact_num_cmp(y, '0') != 0 {
				r := cx.cx_exact_mod(x, y) or { return none }
				x, y = y, r
			}
			if name == 'math-lcm' {
				if cx.cx_exact_num_cmp(x, '0') == 0 {
					return cx.mk_int(0)
				}
				q := cx.cx_exact_idiv(ints[0], x) or { return none }
				return exact_int_or_bigint(cx.cx_exact_mul(q, ints[1]))
			}
			return exact_int_or_bigint(x)
		}
	}
}

// ── the exact integer power (RULED: GAPS-1; cx-private#1809 §3) ─────────────
//
// `[$math:pow]` and the builtin `[$pow]` (its body) answer an EXACT power when
// the base is an exact integer (int / bigint) and the exponent a non-negative
// int: an int while the power fits int64, a bigint past it — the family's one
// integral representation (exact_int_or_bigint). Every other operand pair (a
// negative int exponent, a float operand) keeps the float answer, and a decimal
// operand keeps its CXER3002 refusal (math.md §4.4). The power is computed in
// i64 by squaring while it fits, then over math.big, never through f64 — 9^39
// is 16423203268260658146231467800709255289, not 1.6423203268260657e37.
//
// A result wider than math_pow_exact_max_bits refuses CXER3000 rather than
// running the process out of memory (a bigint has no other bound).
const math_pow_exact_max_bits = u64(1) << 20

// math_exact_int_pow answers the exact power, a CXER3000 refusal past the
// width bound, or none when the operands are not the exact pair (the caller
// keeps its float lane).
fn math_exact_int_pow(b cx.Node, e cx.Node) ?cx.Node {
	if !b.is_scalar_node() || !e.is_scalar_node() {
		return none
	}
	bsn := b.scalar_node()
	esn := e.scalar_node()
	if esn.data_type != cx.ScalarType.int_type || !esn.value.is_int() {
		return none
	}
	ev := esn.value.int_value()
	if ev < 0 {
		return none
	}
	// cx-private#1843 §22 (RULED: STREAM-1): a decimal base to a
	// non-negative int power is exact and finite — `[$pow 1.13 2]` is
	// 1.2769, what `*` answers — bounded as the integer power is.
	if bsn.data_type == cx.ScalarType.decimal_type {
		return math_exact_decimal_pow(bsn, ev)
	}
	if bsn.data_type != cx.ScalarType.int_type && bsn.data_type != cx.ScalarType.bigint_type {
		return none
	}
	// cx-private#1843 §25 (RULED: STREAM-1): a bigint base keeps its kind,
	// as `*` keeps it; an int base keeps the int-while-it-fits rule.
	keep_big := bsn.data_type == cx.ScalarType.bigint_type
	if bsn.data_type == cx.ScalarType.int_type && bsn.value.is_int() {
		if r := math_checked_ipow(bsn.value.int_value(), ev) {
			return cx.mk_int(r)
		}
	}
	bimg := cx.cx_exact_num_image(bsn) or { return none }
	// |base| <= 1: the power is 0, 1 or -1 at any exponent (0^0 is 1).
	if cx.cx_exact_num_cmp(cx.cx_exact_abs(bimg), '1') <= 0 {
		sign := cx.cx_exact_num_cmp(bimg, '0')
		mut r := i64(1)
		if sign == 0 {
			r = if ev == 0 { i64(1) } else { i64(0) }
		} else if sign < 0 && ev % 2 == 1 {
			r = -1
		}
		if keep_big {
			return cx.mk_scalar(.bigint_type, cx.sv_string(r.str()))
		}
		return cx.mk_int(r)
	}
	bi := big.integer_from_string(bimg) or { return none }
	// cx-private#1825: the bound is on the power's TRUE width. With L the
	// bit length of |base| (>= 2 here), |base|^ev is between (L-1)·ev + 1 and
	// L·ev bits wide: past the bound at its narrowest it refuses unbuilt;
	// within it at its widest it is built; between, it is built (at most
	// twice the bound) and its measured width decides. A power exactly
	// 2^20 bits wide answers — only a wider one refuses.
	l := u64(bi.bit_len())
	lower := (l - 1) * u64(ev) + 1
	if u64(ev) > math_pow_exact_max_bits || lower > math_pow_exact_max_bits {
		return mk_err(math_err_overflow,
			'E_MATH_OVERFLOW: pow: the exact power ${bimg}^${ev} is at least ${lower} bits wide, wider than ${math_pow_exact_max_bits} bits (math.md §3.2)')
	}
	p := bi.pow(u32(ev))
	if l * u64(ev) > math_pow_exact_max_bits {
		w := u64(p.bit_len())
		if w > math_pow_exact_max_bits {
			return mk_err(math_err_overflow,
				'E_MATH_OVERFLOW: pow: the exact power ${bimg}^${ev} is ${w} bits wide, wider than ${math_pow_exact_max_bits} bits (math.md §3.2)')
		}
	}
	if keep_big {
		return cx.mk_scalar(.bigint_type, cx.sv_string(p.str()))
	}
	return exact_int_or_bigint(p.str())
}

// math_exact_decimal_pow is a decimal base to a non-negative int power,
// exactly (cx-private#1843 §22): the product `*` answers, by squaring over the
// exact images, under the integer power's 2^20-bit bound on the base's digits.
fn math_exact_decimal_pow(bsn cx.ScalarNode, ev i64) ?cx.Node {
	bimg := cx.cx_exact_num_image(bsn) or { return none }
	digits := bimg.replace('-', '').replace('.', '').trim_left('0')
	if digits != '' {
		bi := big.integer_from_string(digits) or { return none }
		l := u64(bi.bit_len())
		if l > 1 && (u64(ev) > math_pow_exact_max_bits || (l - 1) * u64(ev) + 1 > math_pow_exact_max_bits) {
			return mk_err(math_err_overflow,
				'E_MATH_OVERFLOW: pow: the exact power ${bimg}^${ev} is wider than ${math_pow_exact_max_bits} bits (math.md §3.2)')
		}
	}
	mut acc := '1'
	mut base := bimg
	mut e := ev
	for e > 0 {
		if e & 1 == 1 {
			acc = cx.cx_exact_mul(acc, base)
		}
		e >>= 1
		if e > 0 {
			base = cx.cx_exact_mul(base, base)
		}
	}
	return cx.mk_scalar(.decimal_type, cx.sv_string(acc))
}

// math_checked_ipow is base^e in i64 by squaring, or none past int64. When a
// squaring overflows while exponent bits remain, the power overflows too
// (|base| >= 2 there: the higher bit multiplies the result by that square).
fn math_checked_ipow(base i64, e i64) ?i64 {
	mut result := i64(1)
	mut b := base
	mut n := e
	for n > 0 {
		if n & 1 == 1 {
			result = checked_mul_i64(result, b)?
		}
		n >>= 1
		if n > 0 {
			b = checked_mul_i64(b, b)?
		}
	}
	return result
}

// ── the floored integer division and modulo (RULED: GAPS-1; cx-private#1809
//    §12; math.md §3.1) ─────────────────────────────────────────────────────
//
// `floor-div` rounds the quotient toward negative infinity and `floor-mod`
// answers the remainder with the DIVISOR's sign, so `a = b × floor-div(a, b) +
// floor-mod(a, b)` holds for every sign (Python's `//` and `%`) — where `%`,
// `$mod`, `$div` and `$idiv` truncate toward zero and take the dividend's
// sign. Both are exact over int and bigint: the int pair computes in i64, the
// one i64 cell whose quotient leaves int64 (MIN floor-div -1 = 2^63, also the
// cell `%` traps on in hardware) and every bigint operand compute over the
// exact integer images, and the result is an int while it fits int64 and a
// bigint past it (exact_int_or_bigint) — never a CXER3000, never through f64.
// A zero divisor refuses CXER0101 as `$div` / `$mod` do; an operand that is not
// an integer (a float, a decimal, a non-number) refuses CXER0100.
fn math_floor_divmod(name string, args []cx.Node) cx.Node {
	head := '\$math:' + name.all_after('math-')
	if args.len != 2 {
		return mk_err('cx-err:CXER0100', '${head}: expected 2 arguments, got ${args.len}')
	}
	// cx-private#1843 §16 (RULED: STREAM-1): a float or decimal operand is
	// floored too — Python's `-90.0 % 360` is 270.0.
	if r := math_floor_divmod_real(name, head, args) {
		return r
	}
	mut sns := []cx.ScalarNode{cap: 2}
	for i, a in args {
		sn := atomize_exact_num(a) or { return math_floor_operand_err(head, i) }
		if sn.data_type != cx.ScalarType.int_type && sn.data_type != cx.ScalarType.bigint_type {
			return math_floor_operand_err(head, i)
		}
		sns << sn
	}
	want_div := name == 'math-floor-div'
	if sns[0].data_type == cx.ScalarType.int_type && sns[1].data_type == cx.ScalarType.int_type
		&& sns[0].value.is_int() && sns[1].value.is_int() {
		a := sns[0].value.int_value()
		b := sns[1].value.int_value()
		if b == 0 {
			return mk_err('cx-err:CXER0101', 'division by zero')
		}
		if !(a == math_i64_min && b == -1) {
			mut q := a / b
			mut r := a % b
			// the truncated pair, moved one step down when the remainder's
			// sign disagrees with the divisor's (neither step can overflow:
			// r and b have opposite signs, and q = MIN only with r = 0).
			if r != 0 && (r < 0) != (b < 0) {
				q -= 1
				r += b
			}
			return cx.mk_int(if want_div { q } else { r })
		}
	}
	ai := cx.cx_exact_num_image(sns[0]) or { return math_floor_operand_err(head, 0) }
	bi := cx.cx_exact_num_image(sns[1]) or { return math_floor_operand_err(head, 1) }
	q, r := cx.cx_exact_int_divmod(ai, bi) or {
		if err.msg().contains('zero') {
			return mk_err('cx-err:CXER0101', 'division by zero')
		}
		return mk_err('cx-err:CXER0100', '${head}: ${err.msg()}')
	}
	rs := cx.cx_exact_num_cmp(r, '0')
	bs := cx.cx_exact_num_cmp(bi, '0')
	if rs != 0 && (rs < 0) != (bs < 0) {
		return exact_int_or_bigint(if want_div { cx.cx_exact_sub(q, '1') } else { cx.cx_exact_add(r, bi) })
	}
	return exact_int_or_bigint(if want_div { q } else { r })
}

// ── the exact integer square root (RULED: GAPS-1; cx-private#1813 §6;
//    math.md §3.2) ────────────────────────────────────────────────────────────
//
// `isqrt(n)` is the floor of the square root of a non-negative int or bigint,
// computed in integer arithmetic only — never through a binary float, which
// answers 10^9 for 999999999999999999 where the root is 999999999. An int runs
// Newton's iteration in u64 (no step overflows: x <= n <= 2^63 - 1); a bigint
// runs math.big's digit-by-digit root, checked against r^2 <= n < (r + 1)^2.
// The answer is an int when it fits int64 — always for an int argument — and a
// bigint otherwise (exact_int_or_bigint). A negative argument refuses CXER3003
// (E_MATH_DOMAIN_ERROR); a float or decimal, integral or not, refuses CXER0100
// as floor-div refuses it.
fn math_isqrt(args []cx.Node) cx.Node {
	head := '\$math:isqrt'
	if args.len != 1 {
		return mk_err('cx-err:CXER0100', '${head}: expected 1 argument, got ${args.len}')
	}
	sn := atomize_exact_num(args[0]) or { return math_isqrt_operand_err(head) }
	if sn.data_type == cx.ScalarType.int_type && sn.value.is_int() {
		v := sn.value.int_value()
		if v < 0 {
			return math_isqrt_domain_err(head, v.str())
		}
		return cx.mk_int(i64(math_isqrt_u64(u64(v))))
	}
	if sn.data_type != cx.ScalarType.bigint_type {
		return math_isqrt_operand_err(head)
	}
	img := cx.cx_exact_num_image(sn) or { return math_isqrt_operand_err(head) }
	if cx.cx_exact_num_cmp(img, '0') < 0 {
		return math_isqrt_domain_err(head, img)
	}
	n := big.integer_from_string(img) or { return math_isqrt_operand_err(head) }
	mut r := n.isqrt_checked() or { return math_isqrt_domain_err(head, img) }
	one := big.integer_from_int(1)
	for n < r * r {
		r = r - one
	}
	for !(n < (r + one) * (r + one)) {
		r = r + one
	}
	return exact_int_or_bigint(r.str())
}

// ── the exact integer k-th root (RULED: STREAM-1; cx-private#1843 §15;
//    math.md §3.2) ─────────────────────────────────────────────────────────────
//
// `iroot(n, k)` is the floor of the k-th root of a non-negative int or bigint
// — the largest r with r^k <= n — computed in integer arithmetic only, at any
// size, by isqrt's rule (`[$math:iroot 27 3]` is 3, `[$math:iroot 26 3]` is 2).
// Newton's iteration from above over math.big, then checked against
// r^k <= n < (r + 1)^k. An int while it fits int64, a bigint past it. A
// negative n refuses CXER3003; k must be an int >= 1 (CXER0100 otherwise, as
// a float or decimal n is).
fn math_iroot(args []cx.Node) cx.Node {
	head := '\$math:iroot'
	if args.len != 2 {
		return mk_err('cx-err:CXER0100', '${head}: expected 2 arguments, got ${args.len}')
	}
	sn := atomize_exact_num(args[0]) or { return math_iroot_operand_err(head) }
	if sn.data_type != cx.ScalarType.int_type && sn.data_type != cx.ScalarType.bigint_type {
		return math_iroot_operand_err(head)
	}
	ksn := atomize_exact_num(args[1]) or { return math_iroot_k_err(head) }
	if ksn.data_type != cx.ScalarType.int_type || !ksn.value.is_int() || ksn.value.int_value() < 1 {
		return math_iroot_k_err(head)
	}
	k := ksn.value.int_value()
	img := cx.cx_exact_num_image(sn) or { return math_iroot_operand_err(head) }
	if cx.cx_exact_num_cmp(img, '0') < 0 {
		return mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: ${head}: ${img} is negative — the integer root is defined over the non-negative integers (math.md §3.2)')
	}
	if k == 1 {
		return exact_int_or_bigint(img)
	}
	n := big.integer_from_string(img) or { return math_iroot_operand_err(head) }
	bl := n.bit_len()
	if bl == 0 {
		return cx.mk_int(0)
	}
	if k >= i64(bl) {
		// 2^k > n >= 1, so the root is 1
		return cx.mk_int(1)
	}
	ku := u32(k)
	kb := big.integer_from_i64(k)
	km1 := big.integer_from_i64(k - 1)
	one := big.integer_from_int(1)
	// a start above the root: 2^ceil(bl/k)
	mut x := one.left_shift(u32((i64(bl) + k - 1) / k))
	for {
		y := (km1 * x + n / x.pow(ku - 1)) / kb
		if !(y < x) {
			break
		}
		x = y
	}
	for n < x.pow(ku) {
		x = x - one
	}
	for !(n < (x + one).pow(ku)) {
		x = x + one
	}
	return exact_int_or_bigint(x.str())
}

fn math_iroot_operand_err(head string) cx.Node {
	return mk_err('cx-err:CXER0100',
		'${head}: argument 1 is not an integer — iroot is exact over int and bigint; [\$math:floor] or [cast … :int] a float or decimal first (math.md §3.2)')
}

fn math_iroot_k_err(head string) cx.Node {
	return mk_err('cx-err:CXER0100',
		'${head}: argument 2 (the root degree k) must be an int >= 1 (math.md §3.2)')
}

// math_isqrt_u64 is floor(sqrt(n)) by Newton's iteration from above: the
// sequence x, (x + n / x) / 2 decreases strictly until it reaches the root.
fn math_isqrt_u64(n u64) u64 {
	if n < 2 {
		return n
	}
	mut x := n
	mut y := (x + 1) / 2
	for y < x {
		x = y
		y = (x + n / x) / 2
	}
	return x
}

fn math_isqrt_domain_err(head string, img string) cx.Node {
	return mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: ${head}: ${img} is negative — the integer square root is defined over the non-negative integers (math.md §3.2)')
}

fn math_isqrt_operand_err(head string) cx.Node {
	return mk_err('cx-err:CXER0100',
		'${head}: the argument is not an integer — isqrt is exact over int and bigint; [\$math:floor] or [cast … :int] a float or decimal first, or use [\$math:sqrt] for the float root (math.md §3.2)')
}

fn math_floor_operand_err(head string, i int) cx.Node {
	return mk_err('cx-err:CXER0100',
		'${head}: argument ${i + 1} is not a number — floored division is defined over int, bigint, decimal and float (math.md §3.1)')
}

// math_floor_divmod_real is the floored pair over a float or a decimal
// operand (cx-private#1843 §16): `none` when both operands are integers (the
// exact integer lane above answers) or either is not a number (its refusal
// does). With a float operand both compute in f64 by Python's float_divmod —
// the remainder takes the divisor's sign, the quotient is floor(a/b) as a
// float (`[$math:floor-mod -9.0e1 360]` is 2.7e2). With a decimal and no float
// the remainder is EXACT (a decimal) and the quotient the exact integer
// floor (int while it fits, bigint past it). A zero divisor refuses CXER0101.
fn math_floor_divmod_real(name string, head string, args []cx.Node) ?cx.Node {
	if args.len != 2 {
		return none
	}
	mut has_float := false
	mut has_dec := false
	mut fs := []f64{len: 2}
	mut imgs := []string{len: 2}
	for i, a in args {
		if sn := atomize_exact_num(a) {
			img := cx.cx_exact_num_image(sn) or { return none }
			imgs[i] = img
			fs[i] = strconv.atof64(img) or { 0.0 }
			if sn.data_type == cx.ScalarType.decimal_type {
				has_dec = true
			}
			continue
		}
		u := unwrap_single_item(meta_unwrap(a))
		if u.is_scalar_node() && u.scalar_value().is_float() {
			fs[i] = u.scalar_value().float_value()
			has_float = true
			continue
		}
		return none
	}
	want_div := name == 'math-floor-div'
	if has_float {
		x := fs[0]
		w := fs[1]
		if w == 0.0 {
			return mk_err('cx-err:CXER0101', 'division by zero')
		}
		mut m := math.fmod(x, w)
		mut d := (x - m) / w
		if m != 0.0 {
			if (w < 0.0) != (m < 0.0) {
				m += w
				d -= 1.0
			}
		} else {
			m = math.copysign(0.0, w)
		}
		mut fd := 0.0
		if d != 0.0 {
			fd = math.floor(d)
			if d - fd > 0.5 {
				fd += 1.0
			}
		} else {
			fd = math.copysign(0.0, x / w)
		}
		return cx.mk_float(if want_div { fd } else { m })
	}
	if !has_dec {
		return none
	}
	mut r := cx.cx_exact_mod(imgs[0], imgs[1]) or {
		return mk_err('cx-err:CXER0101', 'division by zero')
	}
	mut q := cx.cx_exact_idiv(imgs[0], imgs[1]) or {
		return mk_err('cx-err:CXER0101', 'division by zero')
	}
	rs := cx.cx_exact_num_cmp(r, '0')
	bs := cx.cx_exact_num_cmp(imgs[1], '0')
	if rs != 0 && (rs < 0) != (bs < 0) {
		r = cx.cx_exact_add(r, imgs[1])
		q = cx.cx_exact_sub(q, '1')
	}
	if want_div {
		return exact_int_or_bigint(q)
	}
	return cx.mk_scalar(.decimal_type, cx.sv_string(r))
}

// ── checked and exact sum / product (RULED: GAPS-2; cx-private#1818 §3) ─────
//
// `math:sum` and `math:product` over ints are checked as `+`, `*` and `$sum`
// are: an int64 overflow refuses CXER3000 E_MATH_OVERFLOW (they wrapped modulo
// 2^64 at exit 0 — 25! answered 7034535277573963776). A bigint or decimal
// member routes the whole fold through the exact digit arithmetic the core
// heads use, so a bigint 1 among the members makes a factorial-sized product
// exact; the result kind is the heads' (decimal when any member is decimal or
// the result carries a fraction, bigint otherwise). A float member among exact
// ones is the L44 mix, refused CXER0100 as the heads refuse it.
fn math_fold_overflow_err(head string) cx.Node {
	return mk_err(math_err_overflow,
		'E_MATH_OVERFLOW: int64 overflow in `${head}` (checked by default; a bigint member makes the fold exact)')
}

fn math_exact_sum_product(name string, xs cx.Node) cx.Node {
	want_sum := name == 'math-sum'
	mut acc := if want_sum { '0' } else { '1' }
	mut any_decimal := false
	for it in math_items(xs) {
		sn := atomize_exact_num(it) or { return math_exact_mix_err(name) }
		if sn.data_type == cx.ScalarType.decimal_type {
			any_decimal = true
		}
		img := cx.cx_exact_num_image(sn) or { return math_exact_mix_err(name) }
		acc = if want_sum { cx.cx_exact_add(acc, img) } else { cx.cx_exact_mul(acc, img) }
	}
	if any_decimal || acc.contains('.') {
		return cx.mk_scalar(.decimal_type, cx.sv_string(acc))
	}
	return cx.mk_scalar(.bigint_type, cx.sv_string(acc))
}

// ── the bit operations over int64 and bigint (RULED: GAPS-2; cx-private#1818
//    §4, §17, §18) ──────────────────────────────────────────────────────────
//
// An int left shift is checked as `*` is: a result that leaves int64 refuses
// CXER3000 (wrapping-shift-left is the modular shift beside it, as
// wrapping-mul is beside `*`). A bigint operand computes over the exact
// integer, as Python's int does: and / or / xor / not / the shifts in two's
// complement sign-extended without bound (right shift floors, -5 >> 1 is -3),
// popcount over a non-negative bigint, trailing-zeros over any non-zero one,
// bit-length over every integer. A bigint whose value fits int64 answers
// exactly as the int of that value does (int and bigint differ only in size);
// a result is an int while it fits int64 and a bigint past it
// (exact_int_or_bigint). The widths a bigint lacks refuse CXER3003 by name:
// popcount and leading-zeros of a negative bigint past int64 (no 64-bit
// two's-complement image), leading-zeros of a bigint past int64. A shift
// count past 2^20 bits on a non-zero bigint refuses CXER3000, the exact pow's
// width bound.
const math_bigint_bit_verbs = ['math-bit-and', 'math-bit-or', 'math-bit-xor', 'math-bit-not',
	'math-bit-shift-left', 'math-bit-shift-right', 'math-popcount', 'math-leading-zeros',
	'math-trailing-zeros', 'math-bit-length', 'math-ilog2']

fn math_shift_overflow_err(x i64, n i64) cx.Node {
	return mk_err(math_err_overflow,
		'E_MATH_OVERFLOW: int64 overflow in `math:bit-shift-left` (${x} << ${n}; checked by default — use wrapping-shift-left for modular shifts, or shift a bigint)')
}

fn math_is_bigint_scalar(n cx.Node) bool {
	sn := atomize_exact_num(n) or { return false }
	return sn.data_type == cx.ScalarType.bigint_type
}

// math_big_of reads an int or bigint operand as a big.Integer; none for any
// other kind (a float, a decimal, a non-number).
fn math_big_of(n cx.Node) ?big.Integer {
	sn := atomize_exact_num(n) or { return none }
	if sn.data_type != cx.ScalarType.int_type && sn.data_type != cx.ScalarType.bigint_type {
		return none
	}
	img := cx.cx_exact_num_image(sn) or { return none }
	return big.integer_from_string(img) or { return none }
}

fn math_big_node(b big.Integer) cx.Node {
	return exact_int_or_bigint(b.str())
}

fn math_big_is_neg(b big.Integer) bool {
	return b < big.integer_from_int(0)
}

fn math_big_fits_i64(b big.Integer) bool {
	return b.bit_len() < 64 || b == big.integer_from_i64(math_i64_min)
}

fn math_bit_int_err(name string, i int) cx.Node {
	head := '\$math:' + name.all_after('math-')
	return mk_err('cx-err:CXER0100',
		'${head}: argument ${i + 1} is not an integer — the bit operations are defined over int and bigint (math.md §3.5)')
}

// math_big_twos applies a two's-complement bitwise op (`and`, `or`, `xor`)
// to two integers of any sign: each is laid in a width one bit wider than
// either magnitude (a negative value as 2^w + v), the op runs over those
// non-negative images, and a result with its top bit set is read back
// negative.
fn math_big_twos(op string, a big.Integer, b big.Integer) big.Integer {
	mut w := a.bit_len()
	if b.bit_len() > w {
		w = b.bit_len()
	}
	w += 1
	m := big.integer_from_int(1).left_shift(u32(w))
	ua := if math_big_is_neg(a) { a + m } else { a }
	ub := if math_big_is_neg(b) { b + m } else { b }
	mut r := match op {
		'and' { ua.bitwise_and(ub) }
		'or' { ua.bitwise_or(ub) }
		else { ua.bitwise_xor(ub) }
	}
	if r.get_bit(u32(w - 1)) {
		r = r - m
	}
	return r
}

// math_big_shr is the floored (arithmetic) right shift of any integer.
fn math_big_shr(a big.Integer, n u32) big.Integer {
	if math_big_is_neg(a) {
		one := big.integer_from_int(1)
		return (a.neg() - one).right_shift(n).neg() - one
	}
	return a.right_shift(n)
}

fn math_big_trailing_zeros(a big.Integer) int {
	m := a.abs()
	mut i := 0
	for !m.get_bit(u32(i)) {
		i++
	}
	return i
}

fn math_bigint_bit_verb(name string, args []cx.Node) cx.Node {
	mut xs := []big.Integer{cap: args.len}
	for i, a in args {
		xs << math_big_of(a) or { return math_bit_int_err(name, i) }
	}
	head := '\$math:' + name.all_after('math-')
	match name {
		'math-bit-and' {
			return math_big_node(math_big_twos('and', xs[0], xs[1]))
		}
		'math-bit-or' {
			return math_big_node(math_big_twos('or', xs[0], xs[1]))
		}
		'math-bit-xor' {
			return math_big_node(math_big_twos('xor', xs[0], xs[1]))
		}
		'math-bit-not' {
			return math_big_node(xs[0].bitwise_com())
		}
		'math-bit-shift-left', 'math-bit-shift-right' {
			if math_big_is_neg(xs[1]) {
				return mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: negative shift count ${xs[1].str()}')
			}
			zero := big.integer_from_int(0)
			if xs[0] == zero {
				return math_int(0)
			}
			if name == 'math-bit-shift-right' {
				if xs[1].bit_len() > 31 {
					return math_int(if math_big_is_neg(xs[0]) { i64(-1) } else { i64(0) })
				}
				return math_big_node(math_big_shr(xs[0], u32(xs[1].int())))
			}
			if xs[1].bit_len() > 31 || u64(xs[1].int()) + u64(xs[0].bit_len()) > math_pow_exact_max_bits {
				return mk_err(math_err_overflow,
					'E_MATH_OVERFLOW: ${head}: the exact shift is wider than ${math_pow_exact_max_bits} bits (math.md §3.5)')
			}
			return math_big_node(xs[0].left_shift(u32(xs[1].int())))
		}
		'math-popcount' {
			if math_big_fits_i64(xs[0]) {
				return math_stdlib_builtin('math-popcount', [cx.mk_int(xs[0].str().i64())]) or { math_int(0) }
			}
			if math_big_is_neg(xs[0]) {
				return mk_err(math_err_domain,
					'E_MATH_DOMAIN_ERROR: ${head}: a negative bigint past int64 has no 64-bit two\'s-complement image to count (math.md §3.5)')
			}
			return math_int(i64(xs[0].bin_str().count('1')))
		}
		'math-leading-zeros' {
			if math_big_fits_i64(xs[0]) {
				return math_stdlib_builtin('math-leading-zeros', [cx.mk_int(xs[0].str().i64())]) or { math_int(0) }
			}
			return mk_err(math_err_domain,
				'E_MATH_DOMAIN_ERROR: ${head}: leading zeros are counted in 64 bits and a bigint past int64 has no 64-bit image — [\$math:bit-length] is its width (math.md §3.5)')
		}
		'math-trailing-zeros' {
			if xs[0] == big.integer_from_int(0) {
				return math_int(64)
			}
			return math_int(i64(math_big_trailing_zeros(xs[0])))
		}
		'math-bit-length' {
			return math_int(i64(xs[0].abs().bit_len()))
		}
		else {
			// math-ilog2: floor(log2 n) for n >= 1, exact at any width.
			if !(big.integer_from_int(0) < xs[0]) {
				return mk_err(math_err_domain,
					'E_MATH_DOMAIN_ERROR: ${head}: the integer log2 is defined for n >= 1 (got ${xs[0].str()})')
			}
			return math_int(i64(xs[0].bit_len() - 1))
		}
	}
}

// ── a float with no int value (RULED: GAPS-2; cx-private#1818 §5) ───────────
//
// `$floor`, `$ceiling`, `$round`, `math:round`, `math:round-half-up` and
// `math:truncate` convert a float to an integer. NaN and the infinities have
// no integer value and refuse CXER3003 E_MATH_DOMAIN_ERROR (they answered 0 or
// a saturated int64 bound at exit 0 — `$floor` of log10(0) was
// 9223372036854775807). A finite float at or past 2^63 in magnitude is already
// integral, so every rounding of it is itself: its exact bigint (Python's
// math.floor(1e30) is 1000000000000000019884624838656). float_int_guard
// answers that refusal or that bigint, or none for a float inside int64 (the
// caller's own rounding then runs). The `[cast … :int]` arm refuses CXER0290
// instead (the target is int64 by name).
fn float_fits_i64(x f64) bool {
	return x >= -9.223372036854775808e18 && x < 9.223372036854775808e18
}

fn float_int_guard(x f64, head string) ?cx.Node {
	if math.is_nan(x) || math.is_inf(x, 0) {
		return mk_err(math_err_domain,
			'E_MATH_DOMAIN_ERROR: ${head}: float `${x}` has no integer value — NaN and the infinities convert to no int')
	}
	if float_fits_i64(x) {
		return none
	}
	return exact_int_or_bigint(float_integral_image(x))
}

// float_integral_image is the exact decimal digits of an integral finite
// float, read from its IEEE-754 fields (mantissa × 2^exponent), never through
// the shortest-round-trip text.
fn float_integral_image(x f64) string {
	bits := math.f64_bits(x)
	neg := (bits >> 63) != 0
	e := int((bits >> 52) & 0x7ff)
	if e == 0 {
		return '0'
	}
	mant := (bits & ((u64(1) << 52) - 1)) | (u64(1) << 52)
	shift := e - 1075
	mut b := big.integer_from_u64(mant)
	if shift >= 0 {
		b = b.left_shift(u32(shift))
	} else {
		b = b.right_shift(u32(-shift))
	}
	if neg {
		b = b.neg()
	}
	return b.str()
}

// ── math:round-to, correctly rounded (RULED: GAPS-2; cx-private#1818 §12) ───
//
// The float's exact decimal value (every binary float is a finite decimal) is
// rounded half away from zero to `places` decimal places — negative places
// round to a power of ten — on exact digits (cx_exact_div_ctx), and the
// rounded decimal is converted back to the NEAREST float (ties to even) over
// big integers, so the answer is the float Python's round(x, n) family names:
// the one nearest the rounded decimal. NaN, the infinities and zero answer
// themselves; a places count past every float's decimal digits leaves x as
// it is.
fn math_round_to_nearest(x f64, places i64) f64 {
	if math.is_nan(x) || math.is_inf(x, 0) || x == 0.0 {
		return x
	}
	if places > 1100 {
		return x
	}
	if places < -400 {
		return 0.0
	}
	neg := x < 0
	img := float_exact_decimal_image(math.abs(x))
	mut digits := ''
	mut scale := 0
	if places >= 0 {
		r := cx.cx_exact_div_ctx(img, '1', int(places), 'half-up') or { return x }
		if r.contains('.') {
			digits = r.replace('.', '')
			scale = r.all_after('.').len
		} else {
			digits = r
		}
	} else {
		r := cx.cx_exact_div_ctx(img, math_pow10_image(int(-places)), 0, 'half-up') or { return x }
		digits = r.all_before('.') + '0'.repeat(int(-places))
	}
	n := big.integer_from_string(digits) or { return x }
	f := math_decimal_to_f64(n, scale)
	return if neg { -f } else { f }
}

// float_exact_decimal_image is the exact decimal image of a non-negative
// finite float: mantissa × 2^e, a negative e written as mantissa × 5^-e
// over 10^-e.
fn float_exact_decimal_image(x f64) string {
	bits := math.f64_bits(x)
	e := int((bits >> 52) & 0x7ff)
	mut mant := bits & ((u64(1) << 52) - 1)
	mut shift := -1074
	if e != 0 {
		mant |= u64(1) << 52
		shift = e - 1075
	}
	if shift >= 0 {
		return big.integer_from_u64(mant).left_shift(u32(shift)).str()
	}
	k := -shift
	num := big.integer_from_u64(mant) * big.integer_from_int(5).pow(u32(k))
	mut ds := num.str()
	if ds.len <= k {
		ds = '0'.repeat(k - ds.len + 1) + ds
	}
	return ds[..ds.len - k] + '.' + ds[ds.len - k..]
}

// math_decimal_to_f64 is the float nearest n / 10^scale (n >= 0), rounded
// half to even, subnormals included: a quotient of at least 54 bits is
// formed, then cut to the 53-bit mantissa (or fewer, below 2^-1022) with its
// guard and sticky bits.
fn math_decimal_to_f64(n big.Integer, scale int) f64 {
	zero := big.integer_from_int(0)
	if n == zero {
		return 0.0
	}
	q10 := big.integer_from_int(10).pow(u32(scale))
	e := n.bit_len() - q10.bit_len()
	sh := 55 - e
	mut num := n
	mut den := q10
	if sh >= 0 {
		num = n.left_shift(u32(sh))
	} else {
		den = q10.left_shift(u32(-sh))
	}
	q, r := num.div_mod(den)
	mut extra := q.bit_len() - 53
	mut lsb := extra - sh
	if lsb < -1074 {
		extra += -1074 - lsb
		lsb = -1074
	}
	if extra <= 0 {
		return math.ldexp(f64(q.str().u64()), lsb)
	}
	mut mant := q.right_shift(u32(extra))
	half := q.get_bit(u32(extra - 1))
	mut sticky := r != zero
	if !sticky && extra > 1 {
		low := q - q.right_shift(u32(extra - 1)).left_shift(u32(extra - 1))
		sticky = low != zero
	}
	if half && (sticky || mant.is_odd()) {
		mant = mant + big.integer_from_int(1)
	}
	return math.ldexp(f64(mant.str().u64()), lsb)
}

// ── the exact factorial (RULED: GAPS-2; cx-private#1818 §19) ───────────────
//
// n! for n > 20 is a bigint, computed over math.big. A factorial wider than
// math_pow_exact_max_bits (the exact pow's bound) refuses CXER3000 before any
// multiplication — the width is estimated by Stirling's series in floats,
// which is within a few bits for every n past 20.
fn math_factorial_bound_err(n string) cx.Node {
	return mk_err(math_err_overflow,
		'E_MATH_OVERFLOW: factorial(${n}) is wider than ${math_pow_exact_max_bits} bits (math.md §3.7)')
}

fn math_big_factorial(n i64) cx.Node {
	fnn := f64(n)
	bits := (fnn * math.log(fnn) - fnn + 0.5 * math.log(2.0 * math.pi * fnn)) / math.ln2
	if bits > f64(math_pow_exact_max_bits) {
		return math_factorial_bound_err('${n}')
	}
	mut acc := big.integer_from_int(1)
	for i := i64(2); i <= n; i++ {
		acc = acc * big.integer_from_i64(i)
	}
	return math_big_node(acc)
}

// ── the modular power (RULED: GAPS-2; cx-private#1818 §20) ─────────────────
//
// `[$math:pow-mod b e m]` is Python's pow(b, e, m): b^e reduced modulo m
// without forming b^e (square-and-multiply over math.big, so int64 operands
// never overflow an intermediate product), exact over int and bigint. The
// result takes the sign of m, as Python's `%` does (pow(2, 3, -5) is -2); a
// negative e raises the modular inverse of b to -e (pow(3, -1, 7) is 5) and a
// b with no inverse modulo m refuses CXER3003; |m| = 1 answers 0; m = 0
// refuses CXER0101 as `$mod` does; an operand that is not an integer refuses
// CXER0100. The answer is an int while it fits int64 and a bigint past it.
fn math_pow_mod(args []cx.Node) cx.Node {
	if args.len != 3 {
		return mk_err('cx-err:CXER0100', '\$math:pow-mod: expected 3 arguments (base exponent modulus), got ${args.len}')
	}
	mut xs := []big.Integer{cap: 3}
	for i, a in args {
		xs << math_big_of(a) or {
			return mk_err('cx-err:CXER0100',
				'\$math:pow-mod: argument ${i + 1} is not an integer — the modular power is defined over int and bigint (math.md §3.7)')
		}
	}
	zero := big.integer_from_int(0)
	m := xs[2]
	if m == zero {
		return mk_err('cx-err:CXER0101', 'division by zero')
	}
	am := m.abs()
	if am == big.integer_from_int(1) {
		return math_int(0)
	}
	mut b := xs[0].mod_euclid(am)
	mut e := xs[1]
	if math_big_is_neg(e) {
		b = b.mod_inverse(am) or {
			return mk_err(math_err_domain,
				'E_MATH_DOMAIN_ERROR: \$math:pow-mod: base ${xs[0].str()} has no inverse modulo ${m.str()}, so a negative exponent has no value')
		}
		e = e.neg()
	}
	mut r := b.big_mod_pow(e, am) or {
		return mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: \$math:pow-mod: ${err.msg()}')
	}
	if math_big_is_neg(m) && r != zero {
		r = r - am
	}
	return math_big_node(r)
}

// MathMedianItem pairs a median candidate's float view (the sort key) with
// the member itself, so an odd count answers the member in its own kind
// (RULED: GAPS-2; cx-private#1818 §23).
struct MathMedianItem {
	f    f64
	node cx.Node
}
