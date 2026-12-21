module code

// str_windows_view_test.v — https://github.com/cx-home/cx-examples/issues/249
// (k-nucleotide at the official size, cx interpreted vs Python 3.12: peak
// 640.7 MB against 494.8 MB, bar 1.05). k-nucleotide counts the windows of
// one 125 MB string seven times ([$strings:windows] pulled one at a time,
// iter_pull.v's host_pull_str_windows): a window of two letters or more was a
// fresh copy of its k bytes, 125 million copies a report, each the
// collector's garbage. A window of an ASCII string is now a view of the
// string's own bytes — it costs no allocation, and it keeps its string alive
// as long as it is held (the string's block is reached through the view).

fn swv_alloc(prog string) (string, u64) {
	caps_set_all()
	effects_trace_disable()
	g_native_try_off = true
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	a := gc_thread_allocated() - a0
	g_native_try_off = false
	return got.trim_space(), a
}

const swv_head = "[?lib 'cx-stdlib/strings' as=str]\n" +
	"[?def dna (\$n) [\$str:repeat 'GGTATTTTAATTTATAGTAC' \$n]]\n"

// the k-nucleotide occurrences shape: count the windows equal to S
const swv_count = '[?def occ (\$d \$s) [\$count [?for [in \$m [\$str:windows \$d [\$str:length \$s]]] [where [= \$m \$s]] [yield \$m]]]]\n'

fn test_a_window_of_an_ascii_string_allocates_nothing() {
	if compiled_off_skip(@FN) {
		return
	}
	// 20,000 letters x 1 and x 11: 200,000 more windows of each length
	for s in ['GGTA', 'GGTATT', 'GGTATTTTAATT', 'GGTATTTTAATTTATAGT'] {
		small, a1 := swv_alloc(swv_head + swv_count + '[\$occ [\$dna 1000] "${s}"]')
		big, a2 := swv_alloc(swv_head + swv_count + '[\$occ [\$dna 11000] "${s}"]')
		assert small == '1000', 'k=${s.len}: got ${small}'
		assert big == '11000', 'k=${s.len}: got ${big}'
		// the matches are yielded (10,000 more of them) and the string is
		// 200,000 bytes longer; the 200,000 more windows themselves cost next
		// to nothing: no copy of the window (iter_pull.v's windows hook) and no
		// fresh memo backing at each trim of the source (iter_trim_to compacts
		// in place) — 95.8 B a window with the copy gone and the trim cloning
		per := f64(i64(a2) - i64(a1) - 200_000) / 200_000.0
		assert per < 8.0, 'k=${s.len}: ${per:.2f} B a window (${a1} -> ${a2} B)'
	}
}

fn test_a_window_is_the_text_of_its_letters() {
	// a view is a string like any other: compared, grouped, joined, printed,
	// read as a number, cased, and held after its string's other readers are gone
	got, _ := swv_alloc(swv_head +
		'[?let [= \$w [\$str:windows "AC1234GT" 4]]\n' +
		'  [\$str:join ([\$str:join \$w ","], [\$sum [?for [in \$m \$w] [where [= \$m "1234"]] [yield [+ [\$str:to-int \$m] 1]]]],\n' +
		'               [\$str:lower [\$nth [?to-array \$w] 1]], [\$str:length [\$nth [?to-array \$w] 5]]) "|"]]')
	assert got == "'AC12,C123,1234,234G,34GT|1235|ac12|4'", 'got ${got}'
	freq, _ := swv_alloc(swv_head +
		'[\$str:join [?for [in \$m [\$str:windows "GATTACA" 2]] [group-by \$m] [order-by \$count desc \$m desc] [yield [?str "{\$m}={\$count}"]]] " "]')
	assert freq == "'TT=1 TA=1 GA=1 CA=1 AT=1 AC=1'", 'got ${freq}'
}

fn test_a_window_held_past_its_string_keeps_its_letters() {
	// the windows of a string built in the def and dropped: the held windows'
	// letters stay (the view reaches the string's block), across a collection
	got, _ := swv_alloc(swv_head +
		'[?def keep (\$n) [?to-array [?for [in \$m [\$str:windows [\$dna \$n] 18]] [where [= \$m "GGTATTTTAATTTATAGT"]] [yield \$m]]]]\n' +
		'[?let [= \$k [\$keep 3000]] [= \$junk [\$count [\$str:windows [\$dna 50000] 3]]]\n' +
		'  [\$str:join ([\$string [\$count \$k]], [\$nth \$k 1], [\$nth \$k 3000]) " "]]')
	assert got == "'3000 GGTATTTTAATTTATAGT GGTATTTTAATTTATAGT'", 'got ${got}'
}

fn test_a_window_of_a_non_ascii_string_is_its_code_points() {
	got, _ := swv_alloc(swv_head + '[\$str:join [\$str:windows "aéb" 2] ","]')
	assert got == "'aé,éb'", 'got ${got}'
}
