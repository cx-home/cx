// token_get_alloc_test.v — https://github.com/cx-home/cx-core-code/issues/443:
// `$session-token-get` of an absent binding answers `[empty]` and allocates
// nothing. The program runs an impure def that yields one call an item and reads
// gc-bytes-allocated-total across the def; a call's bytes are the slope between
// two sizes less the same loop yielding its item.
// The two sizes, 4,200 and 8,000 items, sit inside ONE capacity step (4,096 to
// 8,192) of the result lists the loop fills: no list grows between them, so the
// slope is what each call allocates. Between 2,000 and 12,000 items the same read
// is 196 B, ~172 B of it those lists' doubling, which is core's and not a call's.
// RED (identity e5877e0 on core 20914055b, box-2): 24 B a call, the error object a
// map read with an `or` block builds for a missing key (identity_binding_find).
// The bar is 8 B a call: one allocation of any size is over it.
import os
import testenv

const tga_prog = r"
[?lib 'cx-stdlib/env' as=env]
[?def g scope=private impure [returns any] ($n::int $m::string)
  [$count [?to-sequence [?for [in $i [$range 1 $n]]
    [yield [?if [= $m 'get'] [then [$session-token-get 'h1' 'k']] [else $i]]]]]]]
[?let [= $n [$str-to-int [$nth [$env:argv] 2]]] [= $m [$nth [$env:argv] 3]]
      [= $w [$g 200 $m]]
      [= $s0 [$prof-mem-snapshot]] [= $c [$g $n $m]] [= $s1 [$prof-mem-snapshot]]
  [$env:write-line [?str 'RUN {$c} {[- $s1@gc-bytes-allocated-total $s0@gc-bytes-allocated-total]}']]]
"

const tga_bar = 8

// both inside one capacity step of the loop's result lists
const tga_lo = 4200
const tga_hi = 8000

fn tga_bytes(prog string, n int, m string) i64 {
	r := os.execute('${testenv.cx_bin()} --allow-env ${prog} ${n} ${m} 2>&1')
	line := r.output.split_into_lines().filter(it.starts_with('RUN '))
	assert line.len == 1 && line[0].all_after('RUN ').all_before(' ') == '${n}', 'token-get-alloc: ${n} ${m} answered ${r.output}'
	return line[0].all_after_last(' ').i64()
}

// tga_slope — bytes an item between tga_lo and tga_hi items, the lower of two reads.
fn tga_slope(prog string, m string) i64 {
	mut low := i64(-1)
	for _ in 0 .. 2 {
		s := (tga_bytes(prog, tga_hi, m) - tga_bytes(prog, tga_lo, m)) / (tga_hi - tga_lo)
		if low < 0 || s < low {
			low = s
		}
	}
	return low
}

fn test_an_absent_binding_token_read_allocates_nothing() {
	dir := os.join_path(os.temp_dir(), 'cx-tga-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'tga.cx')
	os.write_file(prog, tga_prog) or { panic(err) }
	call := tga_slope(prog, 'get') - tga_slope(prog, 'x')
	println('token-get-alloc: ${call} B a call (bar ${tga_bar})')
	assert call <= tga_bar, 'session-token-get of an absent binding allocates ${call} B a call, over ${tga_bar}'
}
