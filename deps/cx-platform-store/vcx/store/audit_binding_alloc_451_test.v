module store

// audit_binding_alloc_451_test.v — https://github.com/cx-home/cx-core-code/issues/451
// slice (1): `$audit-binding` with no binding installed answers `[]` and allocates
// nothing of its own. The audit natives are declared to audit_stdlib_builtin alone
// (ring2_direct_register: a call skips the chain walk) and the no-argument ones to
// keep no argument array (ring2_args_unkept_register); the unbound answer is one
// shared empty sequence.
// The program runs an impure def that yields one call an item and reads
// gc-bytes-allocated-total across the def; a call's bytes are the slope between
// two sizes less the same loop yielding its item. The two sizes, 4,200 and 8,000
// items, sit inside ONE capacity step (4,096 to 8,192) of the result lists the loop
// fills, so no list grows between them (as identity's token_get_alloc_test.v).
// RED (store 47a9ade2 on core ac3e01ec0 + identity 7c2af52, box-2): 123 B a call,
// the unbound answer's element. GREEN reads 9 B a call: core's own, the 0-length
// argument array exec_call_e_a makes for a call with no argument (lldb on cx-dev:
// __new_array_with_default < CRun_exec_call_e_a; an `audit-mark-emitted` call reads
// the same 9 B) — not the native's. The bar is 16 B a call: the answer's element or
// any allocation of the native's own is over it.
import code { render_canonical }
import os
import testenv

const aba_prog = r"
[?lib 'cx-stdlib/env' as=env]
[?def g scope=private impure [returns any] ($n::int $m::string)
  [$count [?to-sequence [?for [in $i [$range 1 $n]]
    [yield [?if [= $m 'abind'] [then [$audit-binding]] [else $i]]]]]]]
[?let [= $n [$str-to-int [$nth [$env:argv] 2]]] [= $m [$nth [$env:argv] 3]]
      [= $w [$g 200 $m]]
      [= $s0 [$prof-mem-snapshot]] [= $c [$g $n $m]] [= $s1 [$prof-mem-snapshot]]
  [$env:write-line [?str 'RUN {$c} {[- $s1@gc-bytes-allocated-total $s0@gc-bytes-allocated-total]} {[$count [$audit-binding]]}']]]
"

const aba_bar = 16

const aba_lo = 4200
const aba_hi = 8000

// aba_bytes answers the bytes the def allocated over n items, and checks the
// unbound answer is still the empty sequence
fn aba_bytes(prog string, n int, m string) i64 {
	r := os.execute('CX_NATIVE=0 ${testenv.cx_bin()} --allow-env ${prog} ${n} ${m} 2>&1')
	line := r.output.split_into_lines().filter(it.starts_with('RUN '))
	// an unbound read answers the empty sequence, which a yield gathers as no item
	want := if m == 'abind' { '0' } else { '${n}' }
	assert line.len == 1 && line[0].all_after('RUN ').all_before(' ') == want, 'audit-binding-alloc: ${n} ${m} answered ${r.output}'
	assert line[0].all_after_last(' ') == '0', 'audit-binding unbound is not the empty sequence: ${r.output}'
	return line[0].all_after('RUN ').all_after(' ').all_before(' ').i64()
}

// aba_slope — bytes an item between aba_lo and aba_hi items, the lower of two reads
fn aba_slope(prog string, m string) i64 {
	mut low := i64(-1)
	for _ in 0 .. 2 {
		s := (aba_bytes(prog, aba_hi, m) - aba_bytes(prog, aba_lo, m)) / (aba_hi - aba_lo)
		if low < 0 || s < low {
			low = s
		}
	}
	return low
}

fn test_an_unbound_audit_binding_read_allocates_nothing() {
	dir := os.join_path(os.temp_dir(), 'cx-aba451-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'aba.cx')
	os.write_file(prog, aba_prog) or { panic(err) }
	call := aba_slope(prog, 'abind') - aba_slope(prog, 'x')
	println('audit-binding-alloc: ${call} B a call (bar ${aba_bar})')
	assert call <= aba_bar, 'audit-binding unbound allocates ${call} B a call, over ${aba_bar}'
}

// the unbound answer, shared, renders as the empty sequence on every read
fn test_the_unbound_answer_is_the_empty_sequence_each_read() {
	a := audit_stdlib_builtin('audit-binding', []) or { panic('none') }
	b := audit_stdlib_builtin('audit-binding', []) or { panic('none') }
	assert render_canonical(a) == render_canonical(jrn_empty())
	assert render_canonical(b) == render_canonical(jrn_empty())
}

