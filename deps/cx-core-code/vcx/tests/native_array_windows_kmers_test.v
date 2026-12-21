module main

import os
import testenv

// native_array_windows_kmers_test.v (not *_windows_test.v: V reads that suffix as the OS) — the native backend takes [$array:windows A K] over
// an array of any element shape (cx-private#1961, DIVERGE-1): k-nucleotide's
// k-mers, `[?for [in $w [$array:windows $letters $k]] [yield [$str:join $w '']]]`
// over A[s], were refused as `call_d array:windows`, so its counts stayed off
// the native backend. Each window is a view of the array's items; K above the
// size answers no window; K below 1 leaves for the compiled tree, whose walker
// refuses it. A string = / != compares bytes (the occurrences' [where [= $m $s]]
// was the next refusal). The answers equal the walker's (CX_COMPILED_DEFS=0) and the
// compiled tree's (CX_NATIVE=0), and no trace line names array:windows.

const windows_programs = [
	// k-nucleotide's kmers and occurrences over A[s], K from 1 to above the size
	'[?lib \x27cx-stdlib/array\x27 as=array]
[?lib \x27cx-stdlib/strings\x27 as=str]
[?def kmers (\$letters \$k) [?for [in \$w [\$array:windows \$letters \$k]] [yield [\$str:join \$w \x27\x27]]]]
[?def occ (\$letters \$s) [\$count [?for [in \$m [\$kmers \$letters [\$str:length \$s]]] [where [= \$m \$s]] [yield \$m]]]]
[?let [= \$l [?to-array [\$str:split \x27GGTATTTTAATTGGTA\x27 \x27\x27]]]
  {k1: [\$kmers \$l 1], k2: [\$kmers \$l 2], k3: [\$kmers \$l 3], k17: [\$kmers \$l 17], k16: [\$kmers \$l 16],
   ggt: [\$occ \$l \x27GGT\x27], ggta: [\$occ \$l \x27GGTA\x27], tt: [\$occ \$l \x27TT\x27]}]',
	// over A[i]: each window summed, and the windows themselves as the answer
	'[?lib \x27cx-stdlib/array\x27 as=array]
[?def wsum (\$xs \$k) [?for [in \$w [\$array:windows \$xs \$k]] [yield [\$sum \$w]]]]
[?def wins (\$xs \$k) [?for [in \$w [\$array:windows \$xs \$k]] [yield \$w]]]
[?let [= \$a [?to-array [\$range 1 9]]]
  {s1: [\$wsum \$a 1], s3: [\$wsum \$a 3], s9: [\$wsum \$a 9], s10: [\$wsum \$a 10], w4: [\$wins \$a 4], w2: [\$wins \$a 2]}]',
	// K below 1: the walker\x27s refusal, on every backend
	'[?lib \x27cx-stdlib/array\x27 as=array]
[?def wsum (\$xs \$k) [?for [in \$w [\$array:windows \$xs \$k]] [yield [\$sum \$w]]]]
[?let [= \$a [?to-array [\$range 1 5]]] {a: [\$wsum \$a 2], b: [\$wsum \$a 3], c: [\$wsum \$a 1], d: [\$wsum \$a 0]}]',
]

fn test_the_native_backend_takes_array_windows() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off, nothing to grade
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_windows_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	for i, prog in windows_programs {
		walker := os.execute('CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
		compiled := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
		native := os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
		assert compiled.exit_code == walker.exit_code && compiled.output == walker.output, 'program ${i}: compiled ${compiled.output} vs walker ${walker.output}'
		lines := native.output.split_into_lines()
		refused := lines.filter(it.starts_with('cx-native: refused') && (it.contains('array:windows')
			|| it.contains('at op =')))
		assert refused.len == 0, 'program ${i}: the native backend refused array:windows or a string =: ${refused}'
		assert native.exit_code == walker.exit_code, 'program ${i}: native exit ${native.exit_code} vs walker ${walker.exit_code}: ${native.output}'
		assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'program ${i}: native ${native.output} vs walker ${walker.output}'
		if i < 2 {
			assert walker.exit_code == 0, 'program ${i}: ${walker.output}'
			assert lines.any(it.starts_with('cx-native: ') && it.contains('/cx-native/')), 'program ${i}: the native backend never loaded a function: ${native.output}'
		} else {
			assert walker.exit_code != 0, 'program ${i} should be refused: ${walker.output}'
		}
	}
}
