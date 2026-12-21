module code

// ft_stopwords_once_test.v — cx-platform-store#57: the bundled English
// stopword set is built once. ft_run_pipeline and ft_run_pipeline_slots
// split the stopword list and built a fresh map on every call — once for a
// document's default stream and once for each of its fields, on every
// document a full-text index folds (the daemon's largest share of a bulk load).

// The ref_ functions are the pipeline as it read before the fix.
fn ref_ft_stopwords_for(language string) map[string]bool {
	mut set := map[string]bool{}
	if language == 'en' {
		for w in ft_stopwords_en.split(' ') {
			set[w] = true
		}
	}
	return set
}

fn ref_ft_run_pipeline(raw []string, p FtPipeline) []string {
	mut out := []string{}
	stop := if p.stopwords_mode == 'default' {
		ref_ft_stopwords_for(p.language)
	} else if p.stopwords_mode == 'custom' {
		p.stopwords_set
	} else {
		map[string]bool{}
	}
	for tok0 in raw {
		mut tok := tok0
		if !p.case_sensitive {
			tok = tok.to_lower()
		}
		if p.stopwords_mode != 'none' && tok in stop {
			continue
		}
		if p.stem_lang == 'en' {
			tok = ft_porter2(tok)
		}
		if tok.len == 0 {
			continue
		}
		if tok.runes().len < p.min_token_len {
			continue
		}
		out << tok
	}
	return out
}

fn ref_ft_run_pipeline_slots(raw []string, p FtPipeline) []string {
	mut out := []string{cap: raw.len}
	stop := if p.stopwords_mode == 'default' {
		ref_ft_stopwords_for(p.language)
	} else if p.stopwords_mode == 'custom' {
		p.stopwords_set
	} else {
		map[string]bool{}
	}
	for tok0 in raw {
		mut tok := tok0
		if !p.case_sensitive {
			tok = tok.to_lower()
		}
		if p.stopwords_mode != 'none' && tok in stop {
			out << ''
			continue
		}
		if p.stem_lang == 'en' {
			tok = ft_porter2(tok)
		}
		if tok.len == 0 || tok.runes().len < p.min_token_len {
			out << ''
			continue
		}
		out << tok
	}
	return out
}

fn sw_pipelines() []FtPipeline {
	return [
		FtPipeline{
			language:       'en'
			stem_lang:      'en'
			stopwords_mode: 'default'
			min_token_len:  2
		},
		FtPipeline{
			language:       'en'
			case_sensitive: true
			stem_lang:      'none'
			stopwords_mode: 'default'
			min_token_len:  1
		},
		FtPipeline{
			language:       'fr'
			stem_lang:      'none'
			stopwords_mode: 'default'
			min_token_len:  2
		},
		FtPipeline{
			language:       'en'
			stem_lang:      'en'
			stopwords_mode: 'none'
			min_token_len:  2
		},
		FtPipeline{
			language:       'en'
			stem_lang:      'none'
			stopwords_mode: 'custom'
			stopwords_set:  {
				'foo':   true
				'the':   true
				'Quick': true
			}
			min_token_len:  1
		},
		FtPipeline{
			language:       'de'
			stem_lang:      'none'
			stopwords_mode: 'unknown'
			min_token_len:  3
		},
	]
}

const sw_texts = [
	'The quick brown fox jumps over the lazy dog',
	'THE An AND Of a I x whose Whom whom them their THERE',
	'running runners ran foo Foo FOO quick Quick QUICK',
	"don't stop 1,234.56 naïve café über straße ok",
	'',
	'a',
	"it its it's the these those this",
	'status active lat 40.7128 lon -74.0060 name Ada Lovelace',
]

fn test_pipeline_answers_as_before() {
	for p in sw_pipelines() {
		for text in sw_texts {
			raw := ft_segment(text)
			assert ft_run_pipeline(raw, p) == ref_ft_run_pipeline(raw, p), 'pipeline ${p.stopwords_mode}/${p.language}: ${text}'
			assert ft_run_pipeline_slots(raw, p) == ref_ft_run_pipeline_slots(raw, p), 'slots ${p.stopwords_mode}/${p.language}: ${text}'
			assert ft_tokenize_full(text, p) == ref_ft_run_pipeline(raw, p)
		}
		// every bundled stopword, in either case, answers as before
		words := ft_stopwords_en.split(' ')
		upper := words.map(it.to_upper())
		assert ft_run_pipeline_slots(words, p) == ref_ft_run_pipeline_slots(words, p)
		assert ft_run_pipeline_slots(upper, p) == ref_ft_run_pipeline_slots(upper, p)
		assert ft_run_pipeline(words, p) == ref_ft_run_pipeline(words, p)
	}
}

fn test_pipeline_builds_no_stopword_set_per_call() {
	p := FtPipeline{
		language:       'en'
		stem_lang:      'en'
		stopwords_mode: 'default'
		min_token_len:  2
	}
	empty := []string{}
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut n := 0
	for _ in 0 .. 2_000 {
		// no tokens: the pipeline's only work would be its stopword set
		n += ft_run_pipeline_slots(empty, p).len + ft_run_pipeline(empty, p).len
	}
	after := gc_heap_usage().bytes_since_gc
	assert n == 0
	assert gc_cycles() == c0, 'the pipeline ran a collection'
	assert after - before < 512 * 1024, 'the pipeline allocated ${after - before} bytes over 4,000 empty calls'
}
