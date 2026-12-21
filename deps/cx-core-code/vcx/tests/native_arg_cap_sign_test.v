module main

import os
import testenv

// native_arg_cap_sign_test.v — a def's first native call signs no argument the
// ready call would decline on the item cap (cx-private#2005): a collection of
// more than native_arg_items_cap scalars of one type (k-nucleotide's 500,000
// letters) is not walked for its shape, and the def stays unsigned — no
// library is built for it and no ready call declines it. Lever 7
// (cx-private#1934) admits a def's first sixteen over-cap conversions, so a
// def called four times with 8,000 ints signs, builds and converts them at
// every call (nothing declined); the same def called with a collection under
// the cap signs and builds as before. walker == native. The seventeenth
// over-cap call's decline: native_arg_over_cap_test.v.

const native_cap_def = '[?def tally (\$xs) [\$sum [?for [in \$x \$xs] [yield [* \$x 2]]]]]'

const native_cap_over = '${native_cap_def}
[?let [= \$big [?to-sequence [\$range 1 8000]]] ([\$tally \$big], [\$tally \$big], [\$tally \$big], [\$tally \$big])]'

const native_cap_under = '${native_cap_def}
[?let [= \$small [?to-sequence [\$range 1 8]]] ([\$tally \$small], [\$tally \$small], [\$tally \$small], [\$tally \$small])]'

fn ncap_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

fn test_an_argument_over_the_item_cap_leaves_the_def_unsigned() {
	over := ncap_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', native_cap_over)
	assert over.exit_code == 0, over.output
	under := ncap_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', native_cap_under)
	assert under.exit_code == 0, under.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_ncap_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	env := 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1'
	// four calls with 8,000 ints: within the def's sixteen over-cap
	// conversions — signed, built, nothing declined (lever 7)
	nover := ncap_run(env, native_cap_over)
	assert nover.exit_code == 0, nover.output
	olines := nover.output.split_into_lines()
	built := olines.filter(it.starts_with('cx-native: ') && it.contains('cx-native/'))
	assert built.len > 0, 'a call over the cap within the sixteen signed nothing: ${nover.output}'
	declined := olines.filter(it.starts_with('cx-native: argument') && it.contains('declined'))
	assert declined.len == 0, 'a call over the cap within the sixteen was declined: ${declined}'
	assert olines.filter(!it.starts_with('cx-')).join('\n') == over.output.trim_space(), 'native ${nover.output} vs walker ${over.output}'
	// four calls with 8 ints: the same def signs and builds
	nunder := ncap_run(env, native_cap_under)
	assert nunder.exit_code == 0, nunder.output
	ulines := nunder.output.split_into_lines()
	assert ulines.filter(it.starts_with('cx-native: ') && it.contains('cx-native/')).len > 0, 'the def under the cap built nothing: ${nunder.output}'
	assert ulines.filter(!it.starts_with('cx-')).join('\n') == under.output.trim_space(), 'native ${nunder.output} vs walker ${under.output}'
}
