module code

// ft_porter_alloc_test.v — cx-home/cx-core-code#227: the Porter2 stemmer's
// suffix tables are module constants. Steps 2, 3 and 4 built theirs as array
// literals on every call — once per word stemmed, about 30 small arrays.

// The ref_ functions are the three steps as they read before the fix.
fn ref_ft_porter2_step2(w0 string, r1 int) string {
	mut w := w0
	pairs := [
		['ational', 'ate'],
		['tional', 'tion'],
		['enci', 'ence'],
		['anci', 'ance'],
		['abli', 'able'],
		['entli', 'ent'],
		['izer', 'ize'],
		['ization', 'ize'],
		['ation', 'ate'],
		['ator', 'ate'],
		['alism', 'al'],
		['aliti', 'al'],
		['alli', 'al'],
		['fulness', 'ful'],
		['ousli', 'ous'],
		['ousness', 'ous'],
		['iveness', 'ive'],
		['iviti', 'ive'],
		['biliti', 'ble'],
		['bli', 'ble'],
		['fulli', 'ful'],
		['lessli', 'less'],
		['ogi', 'og'],
		['li', ''],
	]
	for pr in pairs {
		suf := pr[0]
		rep := pr[1]
		if w.ends_with(suf) {
			pos := w.len - suf.len
			if pos < r1 {
				return w
			}
			if suf == 'ogi' {
				if pos > 0 && w[pos - 1] == `l` {
					return w[..pos] + rep
				}
				return w
			}
			if suf == 'li' {
				// delete li only when preceded by a valid li-ending.
				if pos > 0 && ft_is_li_ending(w[pos - 1]) {
					return w[..pos]
				}
				return w
			}
			return w[..pos] + rep
		}
	}
	return w
}

fn ref_ft_porter2_step3(w0 string, r1 int, r2 int) string {
	mut w := w0
	pairs := [
		['ational', 'ate'],
		['tional', 'tion'],
		['alize', 'al'],
		['icate', 'ic'],
		['iciti', 'ic'],
		['ical', 'ic'],
		['ful', ''],
		['ness', ''],
	]
	for pr in pairs {
		suf := pr[0]
		rep := pr[1]
		if w.ends_with(suf) {
			pos := w.len - suf.len
			if pos < r1 {
				return w
			}
			return w[..pos] + rep
		}
	}
	if w.ends_with('ative') {
		pos := w.len - 'ative'.len
		if pos >= r2 {
			return w[..pos]
		}
	}
	return w
}

fn ref_ft_porter2_step4(w0 string, r2 int) string {
	mut w := w0
	sufs := ['ement', 'ance', 'ence', 'able', 'ible', 'ment', 'ant', 'ent', 'ism', 'ate',
		'iti', 'ous', 'ive', 'ize', 'al', 'er', 'ic']
	for suf in sufs {
		if w.ends_with(suf) {
			pos := w.len - suf.len
			if pos >= r2 {
				return w[..pos]
			}
			return w
		}
	}
	// special: ion preceded by s or t
	if w.ends_with('ion') {
		pos := w.len - 3
		if pos >= r2 && pos > 0 && (w[pos - 1] == `s` || w[pos - 1] == `t`) {
			return w[..pos]
		}
	}
	return w
}

const porter_words = ['relational', 'conditional', 'rational', 'valenci', 'hesitanci', 'digitizer',
	'conformabli', 'radicalli', 'differentli', 'vileli', 'analogousli', 'vietnamization', 'predication',
	'operator', 'feudalism', 'decisiveness', 'hopefulness', 'callousness', 'formaliti', 'sensitiviti',
	'sensibiliti', 'triplicate', 'formative', 'formalize', 'electriciti', 'electrical', 'hopeful',
	'goodness', 'revival', 'allowance', 'inference', 'airliner', 'gyroscopic', 'adjustable',
	'defensible', 'irritant', 'replacement', 'adjustment', 'dependent', 'adoption', 'homologou',
	'communism', 'activate', 'angulariti', 'homologous', 'effective', 'bowdlerize', 'cat', 'dog', 'li',
	'ogi', 'logi', 'fully', 'ion', 'sion', 'tion', '']

fn test_porter_steps_answer_as_before() {
	for w in porter_words {
		for r1 in [0, 2, 3, 5] {
			assert ft_porter2_step2(w, r1) == ref_ft_porter2_step2(w, r1), 'step2(${w}, ${r1})'
			for r2 in [0, 3, 5, 7] {
				assert ft_porter2_step3(w, r1, r2) == ref_ft_porter2_step3(w, r1, r2), 'step3(${w})'
			}
			assert ft_porter2_step4(w, r1) == ref_ft_porter2_step4(w, r1), 'step4(${w}, ${r1})'
		}
	}
}

fn test_porter_steps_allocate_no_tables() {
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut n := 0
	for _ in 0 .. 20_000 {
		// 'cat' matches no suffix: every table is walked and the word answered as is
		n += ft_porter2_step2('cat', 0).len + ft_porter2_step3('cat', 0, 0).len + ft_porter2_step4('cat', 0).len
	}
	after := gc_heap_usage().bytes_since_gc
	assert n == 20_000 * 9
	assert gc_cycles() == c0, 'stemming ran a collection'
	assert after - before < 64 * 1024, 'stemming allocated ${after - before} bytes'
}

// The R1/R2 exception prefixes and step 1b's suffixes were per-call array
// literals too (cx-core-code#227): ref_ copies of the two as they read before.
fn ref_ft_compute_r1r2(w string) (int, int) {
	// special exceptions for R1
	mut r1 := w.len
	mut start := 0
	for pfx in ['gener', 'commun', 'arsen'] {
		if w.starts_with(pfx) {
			r1 = pfx.len
			start = pfx.len
			break
		}
	}
	if start == 0 {
		r1 = ft_region_after(w, 0)
	}
	r2 := ft_region_after(w, r1)
	return r1, r2
}

fn ref_ft_porter2_step1b(w0 string, r1 int) string {
	mut w := w0
	if w.ends_with('eed') || w.ends_with('eedly') {
		suf := if w.ends_with('eedly') { 'eedly' } else { 'eed' }
		pos := w.len - suf.len
		if pos >= r1 {
			w = w[..w.len - suf.len] + 'ee'
		}
		return w
	}
	mut matched := false
	mut stem := w
	for suf in ['ingly', 'edly', 'ing', 'ed'] {
		if w.ends_with(suf) {
			cand := w[..w.len - suf.len]
			// test contains a vowel
			mut has_vowel := false
			for i in 0 .. cand.len {
				if ft_byte_is_vowel_y(cand, i) {
					has_vowel = true
					break
				}
			}
			if has_vowel {
				stem = cand
				matched = true
			}
			break
		}
	}
	if !matched {
		return w
	}
	w = stem
	if w.ends_with('at') || w.ends_with('bl') || w.ends_with('iz') {
		return w + 'e'
	}
	if ft_ends_double(w) {
		return w[..w.len - 1]
	}
	r1n := ft_region_after(w, 0)
	if ft_is_short(w, r1n) {
		return w + 'e'
	}
	return w
}

fn test_r1r2_and_step1b_answer_as_before() {
	for w in porter_words {
		a1, a2 := ft_compute_r1r2(w)
		b1, b2 := ref_ft_compute_r1r2(w)
		assert a1 == b1 && a2 == b2, 'r1r2(${w})'
		for r1 in [0, 2, 3, 5] {
			assert ft_porter2_step1b(w, r1) == ref_ft_porter2_step1b(w, r1), 'step1b(${w}, ${r1})'
		}
	}
	for w in ['generous', 'communism', 'arsenal', 'agreed', 'feed', 'hopping', 'fizzed', 'luxuriating',
		'sized', 'filing', 'conflated', 'troubled', 'hoping', 'eedly'] {
		a1, a2 := ft_compute_r1r2(w)
		b1, b2 := ref_ft_compute_r1r2(w)
		assert a1 == b1 && a2 == b2, 'r1r2(${w})'
		assert ft_porter2_step1b(w, 0) == ref_ft_porter2_step1b(w, 0), 'step1b(${w})'
	}
}

fn test_r1r2_and_step1b_allocate_no_tables() {
	w1, w2 := ref_ft_compute_r1r2('cat')
	want := 20_000 * (w1 + w2 + ref_ft_porter2_step1b('cat', 0).len)
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut n := 0
	for _ in 0 .. 20_000 {
		r1, r2 := ft_compute_r1r2('cat')
		n += r1 + r2 + ft_porter2_step1b('cat', 0).len
	}
	after := gc_heap_usage().bytes_since_gc
	assert n == want
	assert gc_cycles() == c0, 'r1r2 / step1b ran a collection'
	assert after - before < 64 * 1024, 'r1r2 / step1b allocated ${after - before} bytes'
}
