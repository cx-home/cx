module code

import cx

// fused_arith.v — cx's multiply-then-add (RULING (OPERATOR) FMA-1 (a),
// cx-private#2051 LEVER 4). A product `[* a … b]` written as an operand of a
// `+` or a `-` is ONE operation with ONE rounding together with that step of
// the fold: `[+ [* a b] c]` is fma(a, b, c), `[- c [* a b]]` is fma(-a, b, c),
// `[- [* a b] c]` is fma(a, b, -c); a product of more factors rounds its
// prefix and fuses its last multiply (`[+ [* 2.0 zr zi] ci]` is
// fma(2.0 * zr, zi, ci)); when the first operand is a product and the next
// operand is a product too, the LATER one fuses into the earlier one's
// rounded value (`[+ [* a b] [* c d]]` is fma(c, d, a * b)). The shape is the
// written one: a product bound by [?let], answered by a def or read from a
// name is its own rounding, never fused. Every tier computes it the same
// way — the walker (eval_fused_arith), the compiled tree (fexpr, exec_nary)
// and generated native code (gen_nary: an explicit __builtin_fma in the C,
// its units still compiled with -ffp-contract=off so the C compiler neither
// adds nor drops a fusion) — so the bits are the same from each (the operator:
// interpreted and native differ in speed and memory, nothing else). The
// float fold of + and * starts from its first operand (no identity add:
// IEEE's signed zero survives, [+ -0.0e0 -0.0e0] is -0.0e0 as Go and Python
// answer it), which the first-operand product needs.

#include <math.h>
#flag -lm

fn C.fma(f64, f64, f64) f64

// fused_mul_add is a * b + c with one rounding: C's fma, correctly rounded
// on every platform (an fmadd on arm64, libm's on an x86-64 without -mfma).
@[inline]
fn fused_mul_add(a f64, b f64, c f64) f64 {
	return C.fma(a, b, c)
}

// FPend is a product operand's two fused factors: `a` the rounded product of
// every factor but the last, `b` the last factor; `on` false for an operand
// that is not a float product (an int product, a name, a literal).
struct FPend {
	a  f64
	b  f64
	on bool
}

// fused_fold is the + (sub false) / - (sub true) fold over float operands
// xs (xs[i] the operand's own value: a product's rounded value) with the
// product operands pend fused into their step as fused_arith.v defines it.
fn fused_fold(sub bool, xs []f64, pend []FPend) f64 {
	mut acc := xs[0]
	mut on := pend[0].on
	for i := 1; i < xs.len; i++ {
		if pend[i].on {
			// acc is the first operand's own rounded value when it was a
			// product: the later product fuses into it
			acc = if sub {
				fused_mul_add(-pend[i].a, pend[i].b, acc)
			} else {
				fused_mul_add(pend[i].a, pend[i].b, acc)
			}
			on = false
		} else if on {
			acc = if sub {
				fused_mul_add(pend[0].a, pend[0].b, -xs[i])
			} else {
				fused_mul_add(pend[0].a, pend[0].b, xs[i])
			}
			on = false
		} else {
			acc = if sub { acc - xs[i] } else { acc + xs[i] }
		}
	}
	return acc
}

// product_prefix_last answers a float product's two fused factors from its
// factors' f64 values: the prefix folded from the first factor, the last
// factor as it is.
fn product_prefix_last(fs []f64) FPend {
	mut a := fs[0]
	for j := 1; j < fs.len - 1; j++ {
		a *= fs[j]
	}
	return FPend{
		a:  a
		b:  fs[fs.len - 1]
		on: true
	}
}

// product_operand answers whether an operand of a `+` / `-` element is the
// written product shape: a `[* …]` element of two or more operands with no
// attribute, no computed name, no glued `::T` and no hole (a hole makes it
// a partial application, evaluated as the operand it is).
fn product_operand(it cx.ProgramNode) bool {
	if it is cx.ProgramLiteral {
		if it.kind != .cx_element || it.name() != '*' || it.items().len < 2 || it.slots().len != 0
			|| it.attrs().len != 0 || it.data_type() != '' || program_items_have_hole(it.items()) {
			return false
		}
		if _ := it.name_expr() {
			return false
		}
		return true
	}
	return false
}

fn has_product_operand(items []cx.ProgramNode) bool {
	for it in items {
		if product_operand(it) {
			return true
		}
	}
	return false
}

// arith_plain reads the operands as eval_operator_element reads them: through
// a `[?meta]` wrapper, and a `[?secret]` consumed (tainted true: the answer is
// tainted back, cxdm.md §12.3).
fn arith_plain(args []cx.Node) ([]cx.Node, bool) {
	mut tainted := false
	mut out := []cx.Node{cap: args.len}
	for a0 in args {
		a := if is_meta_wrapper(a0) { meta_unwrap(a0) } else { a0 }
		if inner := secret_consume(a) {
			tainted = true
			out << inner
		} else {
			out << a
		}
	}
	return out, tainted
}

fn arith_has_err(args []cx.Node) bool {
	for a in args {
		if a.is_element() && is_err_value(a) {
			return true
		}
	}
	return false
}

// eval_fused_arith evaluates a `+` / `-` element whose written operands
// include a product (has_product_operand): every operand in order, a
// product's operands in order, the product's own value the operator's
// answer over them (an int product, an exact product, an err: as before);
// when the fold takes the float lane and a product is a float product the
// fold is fused_fold's. ok false: no operator answers the operands (the
// general path constructs the element).
fn eval_fused_arith(op string, items []cx.ProgramNode, mut env MatchEnv) !(cx.Node, bool) {
	mut vals := []cx.Node{cap: items.len}
	mut pend := []FPend{len: items.len}
	mut fusing := false
	for i, it in items {
		if product_operand(it) {
			pl := it as cx.ProgramLiteral
			mut pv := []cx.Node{cap: pl.items().len}
			for pit in pl.items() {
				pv << eval_node(pit, mut env)!
			}
			v := eval_operator_element('*', pv) or { return cx.Node{}, false }
			vals << v
			plain, _ := arith_plain(pv)
			if !arith_has_err(plain) {
				c := classify_arith(plain)
				if c.lane == .float && c.floats.len == pv.len {
					pend[i] = product_prefix_last(c.floats)
					fusing = true
				}
			}
			continue
		}
		vals << eval_node(it, mut env)!
	}
	if fusing {
		plain, tainted := arith_plain(vals)
		if !arith_has_err(plain) {
			c := classify_arith(plain)
			if c.lane == .float && c.floats.len == plain.len {
				mut r := num_result(fused_fold(op == '-', c.floats, pend), false)
				if tainted {
					r = secret_taint(op, r)
				}
				return r, true
			}
		}
	}
	r := eval_operator_element(op, vals) or { return cx.Node{}, false }
	return r, true
}
