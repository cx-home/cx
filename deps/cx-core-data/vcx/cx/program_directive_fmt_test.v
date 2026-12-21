module cx

// cx-core-data#86 — cx fmt handed back every [?for-map …] and [?for-array …] comprehension — and
// every other directive the data reader did not list — exactly as written.
//
// grammar.ebnf [59]: the data parser recognizes the [127e] ProgramDirName
// names as EvalDirective; only other targets fall through to PI with raw data
// ([59a]'s parallel name set was deleted: [127e] is the one registry). The data
// reader still kept its own list (is_cx_eval_name), and some sixty [127e]
// names were not on it — `for-array`, `for-map`, `do`, `map`, `with-scope`,
// `to-array`, … — so each read as a processing instruction whose body is raw
// text. fmt's data lane emits a PI body verbatim, the verbatim text re-parses
// to the same program, so the data candidate was accepted and the body's
// layout (formatting.md §2: whitespace, layout) was never normalized: the
// source came back unchanged at exit 0.
//
// The bar: every [127e] name reads as an EvalDirective in the data reading; a
// target outside [127e] stays a PI; and fmt formats each spelling — loose
// input in, the canonical text out, fmt(fmt(x)) == fmt(x).

fn first_node_of(src string) Node {
	doc := parse(src) or { panic('${src}: no data reading: ${err}') }
	if doc.prolog.len > 0 {
		return doc.prolog[0]
	}
	assert doc.elements.len > 0, '${src}: no node'
	return doc.elements[0]
}

fn test_every_registered_directive_reads_as_an_eval_directive() {
	for name in directive_names {
		src := '[?${name} 1]'
		n := first_node_of(src)
		assert n.is_eval_directive_node(), '`${src}` read as ${n.kind()}, not an EvalDirective (grammar [59]: a [127e] name is an EvalDirective)'
		assert n.eval_directive_node().name == name
	}
}

fn test_a_target_outside_the_registry_stays_a_processing_instruction() {
	for src in ['[?php echo 1]', '[?xml-stylesheet href="a.xsl"]', '[?for-each-row 1]'] {
		n := first_node_of(src)
		assert n.kind() == .pi_node, '`${src}` read as ${n.kind()}, not a PI'
	}
}

fn fmt_formats(loose string, canonical string) {
	out := fmt_source(loose + '\n') or { panic('fmt declined `${loose}`: ${err}') }
	assert out == canonical, 'fmt of `${loose}` gave `${out}`, want `${canonical}`'
	again := fmt_source(out + '\n') or { panic('fmt of its own output declined: ${out}: ${err}') }
	assert again == out, 'fmt is not idempotent: `${out}` -> `${again}`'
}

fn test_cx_fmt_formats_a_for_map_and_a_for_array_comprehension() {
	fmt_formats('[?for-map [in \$i [\$range 1 3]]  [yield-map \$i [* \$i  2]]]',
		'[?for-map [in \$i [\$range 1 3]] [yield-map \$i [* \$i 2]]]')
	fmt_formats('[?for-map  [in  \$i [\$range 1 3]] [where [> \$i 1]]  [yield-map \$i \$i] [par  4]]',
		'[?for-map [in \$i [\$range 1 3]] [where [> \$i 1]] [yield-map \$i \$i] [par 4]]')
	fmt_formats('[?for-array [in \$i [\$range 1 3]]  [yield-array \$i]]',
		'[?for-array [in \$i [\$range 1 3]] [yield-array \$i]]')
	fmt_formats('[?for-array [in \$i [\$range  1 3]] [yield \$i]]',
		'[?for-array [in \$i [\$range 1 3]] [yield \$i]]')
}

fn test_cx_fmt_formats_the_body_of_every_directive_it_used_to_hand_back() {
	fmt_formats('[?do [+ 1  2]]', '[?do [+ 1 2]]')
	fmt_formats('[?to-array [\$range  1 3]]', '[?to-array [\$range 1 3]]')
	fmt_formats('[?with-scope [= \$x 1]  \$x]', '[?with-scope [= \$x 1] \$x]')
	fmt_formats('[x [?do [+ 1  2]]]', '[x [?do [+ 1 2]]]')
}
