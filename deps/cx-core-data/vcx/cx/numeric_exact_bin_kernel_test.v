module cx

import os

// numeric_exact_bin_kernel_test.v — the binary limb lane's linear loops are
// whole-array kernels with one carry chain (limbs64.h: cx_bl_mul1,
// cx_bl_addn, cx_bl_subn; https://github.com/cx-home/cx-private/issues/2052,
// pi-digits). Per limb, `t = x * m + carry` carried through a 128-bit sum
// is mul + umulh + adds + cinc on arm64, and the next limb's adds waits on
// the cinc: ~2 cycles a limb, where Go's math/big (mulAddVWW, addVV in
// assembly) runs one adcs chain. Once the spigot's names are owned
// (cx-core-code native_own_name_test) these loops are ~80 % of pi-digits'
// OUT (box-2: bl_mul_small_to 49 %, bl_add_to 21 %, bl_sub_to 10 % of the
// samples). The kernels answer the per-limb loop's limbs, in place too
// (DST may be an operand), and on arm64 run at most 0.8 of its time.

struct KRng {
mut:
	s u64
}

fn (mut r KRng) next() u64 {
	mut x := r.s
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	r.s = x
	return x
}

fn (mut r KRng) limbs(n int) []u64 {
	mut v := []u64{len: n}
	for i in 0 .. n {
		v[i] = r.next()
	}
	if n > 0 && r.next() % 3 == 0 {
		v[n - 1] = r.next() % 4 // a short top limb
	}
	if n > 0 && v[n - 1] == 0 {
		v[n - 1] = 1
	}
	return v
}

fn k_ref_mul(x []u64, m u64) []u64 {
	mut d := []u64{len: x.len + 1}
	mut c := u64(0)
	for k in 0 .. x.len {
		d[k] = C.cx_bl_mac(x[k], m, c, 0, &c)
	}
	d[x.len] = c
	bl_trim(mut d)
	return d
}

fn k_ref_add(x []u64, y []u64) []u64 {
	l := if x.len >= y.len { x.len } else { y.len }
	mut d := []u64{len: l + 1}
	mut c := u64(0)
	for k in 0 .. l {
		a := if k < x.len { x[k] } else { u64(0) }
		b := if k < y.len { y[k] } else { u64(0) }
		d[k] = C.cx_bl_add3(a, b, c, &c)
	}
	d[l] = c
	bl_trim(mut d)
	return d
}

fn k_ref_sub(x []u64, y []u64) []u64 {
	mut d := []u64{len: x.len}
	mut b := u64(0)
	for k in 0 .. x.len {
		yk := if k < y.len { y[k] } else { u64(0) }
		d[k] = C.cx_bl_sub3(x[k], yk, b, &b)
	}
	bl_trim(mut d)
	return d
}

fn test_the_limb_kernels_answer_the_per_limb_loops() {
	mut r := KRng{
		s: 0x9e3779b97f4a7c15
	}
	for it in 0 .. 3000 {
		n := if it % 50 == 0 { 3800 } else { int(r.next() % 11) }
		m := int(r.next() % 7)
		x := r.limbs(n)
		y := r.limbs(m)
		f := if it % 4 == 0 { u64(10) } else { r.next() }
		// x * f, fresh and in place
		mut d := []u64{len: x.len + 1}
		bl_mul_small_to(mut d, x, f)
		assert d == k_ref_mul(x, f), 'mul n=${n}'
		mut xi := []u64{len: x.len, cap: x.len + 1}
		for k in 0 .. x.len {
			xi[k] = x[k]
		}
		bl_mul_small_to(mut xi, xi, f)
		assert xi == k_ref_mul(x, f), 'mul in place n=${n}'
		// x + y, both orders, in place in either operand
		want := k_ref_add(x, y)
		l := if x.len >= y.len { x.len } else { y.len }
		mut s := []u64{len: l + 1}
		bl_add_to(mut s, x, y)
		assert s == want, 'add ${n} ${m}'
		bl_add_to(mut s, y, x)
		assert s == want, 'add swapped ${n} ${m}'
		mut xa := []u64{len: x.len, cap: l + 1}
		for k in 0 .. x.len {
			xa[k] = x[k]
		}
		bl_add_to(mut xa, xa, y)
		assert xa == want, 'add in place x ${n} ${m}'
		mut ya := []u64{len: y.len, cap: l + 1}
		for k in 0 .. y.len {
			ya[k] = y[k]
		}
		bl_add_to(mut ya, x, ya)
		assert ya == want, 'add in place y ${n} ${m}'
		// |big| - |small|, in place in the larger
		big := if bl_cmp(x, y) >= 0 { x } else { y }
		small := if bl_cmp(x, y) >= 0 { y } else { x }
		wsub := k_ref_sub(big, small)
		mut ds := []u64{len: big.len}
		bl_sub_to(mut ds, big, small)
		assert ds == wsub, 'sub ${n} ${m}'
		mut bi := big.clone()
		bl_sub_to(mut bi, bi, small)
		assert bi == wsub, 'sub in place ${n} ${m}'
	}
}

const k_cost_c = '#include <stdint.h>
#include <stdio.h>
#include <time.h>
#include "limbs64.h"
static uint64_t xs[3800], ys[3800], ds[3801];
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }
__attribute__((noinline)) static uint64_t ref_mul(uint64_t *d, const uint64_t *x, int64_t n, uint64_t m) {
	uint64_t c = 0; for (int64_t k = 0; k < n; k++) d[k] = cx_bl_mac(x[k], m, c, 0, &c); return c; }
__attribute__((noinline)) static uint64_t ref_add(uint64_t *d, const uint64_t *x, const uint64_t *y, int64_t n) {
	uint64_t c = 0; for (int64_t k = 0; k < n; k++) d[k] = cx_bl_add3(x[k], y[k], c, &c); return c; }
__attribute__((noinline)) static uint64_t ker_mul(uint64_t *d, const uint64_t *x, int64_t n, uint64_t m) { return cx_bl_mul1(d, x, n, m); }
__attribute__((noinline)) static uint64_t ker_add(uint64_t *d, const uint64_t *x, const uint64_t *y, int64_t n) { return cx_bl_addn(d, x, y, n, n); }
int main(void) {
	uint64_t s = 0x9e3779b97f4a7c15ull, acc = 0;
	for (int i = 0; i < 3800; i++) { s ^= s << 13; s ^= s >> 7; s ^= s << 17; xs[i] = s; ys[i] = s * 2654435761ull; }
	double best[4] = {1e9, 1e9, 1e9, 1e9};
	for (int round = 0; round < 41; round++) {
		double t0 = now(); for (int r = 0; r < 500; r++) acc += ref_mul(ds, xs, 3800, 66419 + r);
		double t1 = now(); for (int r = 0; r < 500; r++) acc += ker_mul(ds, xs, 3800, 66419 + r);
		double t2 = now(); for (int r = 0; r < 500; r++) acc += ref_add(ds, xs, ys, 3800);
		double t3 = now(); for (int r = 0; r < 500; r++) acc += ker_add(ds, xs, ys, 3800);
		double t4 = now();
		double v[4] = {t1 - t0, t2 - t1, t3 - t2, t4 - t3};
		for (int j = 0; j < 4; j++) if (v[j] < best[j]) best[j] = v[j];
	}
	printf("mul %.3f add %.3f acc %llu\\n", best[1] / best[0], best[3] / best[2], (unsigned long long)acc);
	return 0;
}
'

fn test_the_limb_kernels_run_one_carry_chain() {
	cc := os.find_abs_path_of_executable('cc') or { return }
	dir := os.join_path(os.temp_dir(), 'cx_bl_kernel_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'k.c')
	bin := os.join_path(dir, 'k')
	os.write_file(src, k_cost_c) or { panic(err) }
	hdir := os.dir(@FILE)
	b := os.execute('${os.quoted_path(cc)} -O2 -I ${os.quoted_path(hdir)} -o ${os.quoted_path(bin)} ${os.quoted_path(src)}')
	assert b.exit_code == 0, 'limbs64.h has no whole-array kernels: ${b.output}'
	$if arm64 {
		// a cost read on a loaded box (the suite's other files, a build
		// beside it): short interleaved rounds, the best of 41 each, and the
		// best of up to three runs (cx-private#2052: box-2 p52b's dgreen1 read
		// the add kernel over 0.8 under load; dgreen2/3 passed)
		mut mul := 9.0
		mut add := 9.0
		mut out := ''
		for _ in 0 .. 3 {
			run := os.execute(os.quoted_path(bin))
			assert run.exit_code == 0, run.output
			parts := run.output.trim_space().split(' ')
			assert parts.len >= 4, run.output
			out += run.output
			if parts[1].f64() < mul {
				mul = parts[1].f64()
			}
			if parts[3].f64() < add {
				add = parts[3].f64()
			}
			if mul <= 0.8 && add <= 0.8 {
				break
			}
		}
		// one adcs chain: ~0.58 / ~0.56 of the per-limb loop's time on box-2
		assert mul <= 0.8, 'cx_bl_mul1 runs ${mul} of the per-limb loop: ${out}'
		assert add <= 0.8, 'cx_bl_addn runs ${add} of the per-limb loop: ${out}'
	}
}
