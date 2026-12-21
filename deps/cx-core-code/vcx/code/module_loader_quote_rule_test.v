module code

// module_loader_quote_rule_test.v — cx-private#2049: `cx build` splits the
// program it carries with module_loader_scan_spans, and that scan must read a
// quote as the program lexer does, or `cx build` refuses a program `cx` runs
// ("MODULE_PARSE: unbalanced `[`"). Three conformance programs did:
//   - program-body-prose-003 / program-purity-020: a quote opens a string only
//     at a token start (RULED: 1521-a, cx.span_token_start_at); glued to a word
//     or a backtick run (`row's`, `filter`'s) it is a prose apostrophe;
//   - program-str-hole-003: the string after `[?str` is a template whose `{…}`
//     holes run to their matching `}` with quoted strings inside them skipped
//     (RULED: 1261-a, cx.str_hole_end), so a hole may carry the template's own
//     quote.

fn mlq_texts(src string) []string {
	spans := module_loader_scan_spans(src) or { return ['ERR ${err.msg()}'] }
	return spans.map(it.text)
}

fn test_a_prose_apostrophe_after_a_backtick_run_does_not_open_a_string() {
	src := '[title under --strict `filter`\'s `::array` + `::function` signature admits the ordinary call]\n'
	assert mlq_texts(src) == [src.trim_space()]
}

fn test_a_prose_apostrophe_inside_a_word_does_not_open_a_string() {
	def := "[?def describe scope=public pure [returns string] (\$x)\n  [?let [= \$note [row the db row's shape]]\n    'the webhook row mentions [?http-service] in its doc text']]"
	call := '[\$describe 1]'
	assert mlq_texts('\n${def}\n${call}\n') == [def, call]
}

fn test_a_str_template_hole_carries_braces_and_the_template_quote() {
	a := '[?str "n={[\$count (\'}\', \'{\', \'"\')]}"]'
	b := '[?str \'v={[\$count ("a", "}")]} {{lit}}\']'
	assert mlq_texts('(${a}, ${b})\n') == [a, b]
}

fn test_a_quote_at_a_token_start_still_shields_its_brackets() {
	// the rule's other half, unchanged: a string opened at a token start keeps
	// a `]` inside it from closing the form
	src := "[?def f () 'a ] b']\n[\$f]"
	assert mlq_texts(src) == ["[?def f () 'a ] b']", '[\$f]']
}

// cx-core-code#478: a triple-quoted string (`'''…'''`, the raw `r'''…'''`) and
// a quote after an `r` prefix at a token start open a string as the program
// lexer reads them — the scan read the `r`'s quote and the third quote of
// `'''` as prose apostrophes, and a bracket inside was counted (a [?lib]
// module holding a regex such as `r'\['` was refused MODULE_PARSE)
fn test_a_triple_single_quoted_string_shields_its_brackets() {
	a := "[?const value '''a]b''']"
	b := "[?const value '''a[b''']"
	c := "[?const pat r'''\\[((?:\\\\.|[^\\\\\\]])*)\\]''']"
	assert mlq_texts('${a}\n${b}\n${c}\n') == [a, b, c]
}

fn test_a_quote_after_an_r_prefix_opens_a_string() {
	a := "[?const value r'a]b']"
	b := "[?const value r'\\[']"
	assert mlq_texts('${a}\n${b}\n') == [a, b]
	// a word ending in `r` keeps its glued quote a prose apostrophe (RULED: 1521-a)
	c := "[note the user's row]"
	assert mlq_texts('${c}\n') == [c]
}

fn test_lib_forms_skip_a_lib_inside_a_triple_single_quoted_string() {
	src := "[?const doc '''[?lib './never.cx' as=n]''']\n[?lib './real.cx' as=r]\n"
	assert module_lib_forms(src) == ["[?lib './real.cx' as=r]"]
}
