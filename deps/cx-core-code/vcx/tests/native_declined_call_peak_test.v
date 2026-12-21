module main

import os
import testenv

// native_declined_call_peak_test.v — https://github.com/cx-home/cx-core-code/issues/475
// (S12 of https://github.com/cx-home/cx-platform-connector/issues/75's design):
// on the connector's sync row the native tier runs 4 small units, and every
// other def is refused host-bound by the cache's mark. Still, the row's peak
// RSS read 1.12 MB over CX_NATIVE=0. vmmap at exit put 0.70 MB of that in cx's
// own code pages (the units' pack is 48 KB), and the rest was transient.
// A def the tier has declined for good (state 3: refused, no unit) still ran a
// costlier call path than under CX_NATIVE=0: sites that take their cheaper path
// only when the whole tier is off (native_is_off) did not count the declined
// def as off. On 02821cf this program (a library whose two defs are both
// refused host-bound, on a warm cache) read A − B = +1.41 MB peak RSS,
// +1.16 MB footprint, and +13 M instructions.
//   a — refused defs only, warm cache: peak RSS native on vs CX_NATIVE=0
//       differs by at most 0.3 MB (median of 3), and the answers agree

const ndc_lib = "[?def digits-from scope=public pure [returns bool] (\$s::string \$i::int \$n::int)
  [?if [> \$i \$n] [then true]
    [else [?if [\$str-contains \"0123456789\" [\$str-slice \$s \$i \$i]]
            [then [\$digits-from \$s [+ \$i 1] \$n]]
            [else false]]]]]
[?def kind-key scope=public pure (\$k::string) [?if [= \$k \"a\"] [then \"x\"] [else \$k]]]"

const ndc_main = "[?lib './ndc_lib.cx' as=hb]
[?let [= \$a [\$sum [?for [in \$k [\$range 1 3000]] [yield [?if [\$hb:digits-from [?if [= [% \$k 7] 0] [then \"12a45\"] [else \"1234567890\"]] 1 5] [then 1] [else 0]]]]]]
  [= \$d [\$count [?to-sequence [?for [in \$k [\$range 1 3000]] [yield [\$hb:kind-key [?if [= [% \$k 2] 0] [then \"a\"] [else \"b\"]]]]]]]]
  (\$a, \$d)]"

// ndc_run runs the program under ENV with /usr/bin/time -l: its output and
// peak RSS in MB (-1 when time printed none)
fn ndc_run(dir string, env string) (string, f64) {
	cx := testenv.cx_bin()
	// the answer goes to a file: the program ends with no newline, and time's
	// own first line would land on the answer's line
	ob := os.join_path(dir, 'o.txt')
	r := os.execute("cd ${os.quoted_path(dir)} && perl -e 'alarm 120; exec @ARGV' sh -c ${os.quoted_path('env ${env} /usr/bin/time -l ${os.quoted_path(cx)} --allow-read main.cx >${os.quoted_path(ob)}')}")
	mut rss := -1.0
	for l in r.output.split_into_lines() {
		if l.contains('maximum resident set size') {
			rss = l.trim_space().all_before(' ').f64() / 1048576.0
		}
	}
	out := os.read_file(ob) or { '' }
	return out.trim_space(), rss
}

fn ndc_median(xs []f64) f64 {
	mut s := xs.clone()
	s.sort()
	return s[s.len / 2]
}

fn test_a_declined_defs_cost_no_peak_over_native_off() {
	$if !macos {
		return // /usr/bin/time -l is macOS's
	}
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_ndc_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'ndc_lib.cx'), ndc_lib) or { panic(err) }
	os.write_file(os.join_path(dir, 'main.cx'), ndc_main) or { panic(err) }
	home := 'HOME=${os.quoted_path(dir)} XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir,
		'.cache'))} CX_MODULE_CACHE=${os.quoted_path(os.join_path(dir, 'mc'))} CX_NATIVE_HOSTBOUND=1'
	// CX_NATIVE_HOSTBOUND=1, the product's default: testenv turns the rule off
	// for every test that does not name it
	// warm: the first run signs each def at its first calls (CX_NATIVE=sync, as
	// native_hostbound_refuse_test does) and keeps both refusals in the cache;
	// the second, as shipped, reads them and keeps the module image
	ndc_run(dir, '${home} CX_NATIVE=sync')
	ndc_run(dir, home)
	cx := testenv.cx_bin()
	tr := os.execute('cd ${os.quoted_path(dir)} && env ${home} CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} --allow-read main.cx')
	assert tr.output.contains("refused digits-from/3: host-bound (the cache's mark)"), 'a: digits-from is not refused by the cache mark (the row reads nothing): ${tr.output}'
	assert !tr.output.contains('cx-native: unit ') && !tr.output.contains('cx-native: ran '), 'a: a unit was generated or ran on the warm cache (the row reads nothing): ${tr.output}'
	mut on := []f64{}
	mut off := []f64{}
	mut out_on := ''
	mut out_off := ''
	for _ in 0 .. 3 {
		o1, r1 := ndc_run(dir, home)
		o2, r2 := ndc_run(dir, '${home} CX_NATIVE=0')
		assert r1 > 0 && r2 > 0, 'a: no peak read: on ${r1} off ${r2}'
		on << r1
		off << r2
		out_on = o1
		out_off = o2
	}
	assert out_on == out_off, 'a: native on answered ${out_on}, CX_NATIVE=0 ${out_off}'
	d := ndc_median(on) - ndc_median(off)
	println('ndc a: peak RSS on ${ndc_median(on):.3f} MB, CX_NATIVE=0 ${ndc_median(off):.3f} MB, A - B ${d:.3f} MB (on ${on}, off ${off})')
	assert d <= 0.3, 'a: declined defs cost ${d:.3f} MB of peak RSS over CX_NATIVE=0 (bar 0.3): on ${on}, off ${off}'
}
