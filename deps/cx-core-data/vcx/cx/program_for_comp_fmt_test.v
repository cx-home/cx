module cx

// cx-core-data#85 — `cx fmt` declined two spellings code.md §7.3 makes legal in
// a comprehension:
//
//   1. a width on `[par]`: the emitter wrote every `.par` clause as `[par]`, so
//      `[par 4]` / `[par max]` canonicalized to `[par]` and the fingerprint
//      (`par_width` / `par_max`) failed closed — were the shape check absent,
//      fmt would have rewritten the program's worker count;
//   2. an execution modifier after the yield (code.md §7.1: `[par]`, `[lazy]`,
//      `[ordered]` and `[fail-fast]` MAY stand after it, §7.3's
//      `[yield [run $t]] [par N]`): the emitter wrote every clause and then the
//      yield, so the clause moved in front of the yield and the element order
//      differed.
//
// The bar: each spelling formats as written — the width and the clause's place
// kept — and fmt(fmt(x)) == fmt(x). (A generator, binding, filter or stream
// operator after the yield stays a parse refusal, §7.1; that is not a fmt case.)

fn for_comp_round_trips(src string) (string, bool) {
	prog := parse_program(src) or { return 'parse: ${err}', false }
	canon := program_node_to_source(prog.body)
	again := parse_program(canon) or { return 'canon does not re-parse: ${canon}: ${err}', false }
	return canon, program_node_to_source(again.body) == canon
		&& prog_shape_of(again) == prog_shape_of(prog)
}

// fmt with doubled spaces in the input, so a no-op (the source handed back
// unchanged) cannot pass for the canonical text.
fn fmt_as_written(canonical string) {
	loose := canonical.replace('] [', ']  [') + '\n'
	out := fmt_source(loose) or { panic('fmt declined `${loose.trim_space()}`: ${err}') }
	assert out == canonical, 'fmt of `${loose.trim_space()}` gave `${out}`, want `${canonical}`'
	again := fmt_source(out + '\n') or { panic('fmt of its own output declined: ${out}: ${err}') }
	assert again == out, 'fmt is not idempotent: `${out}` -> `${again}`'
}

fn test_a_par_width_is_kept_by_the_canonical_form() {
	for src in [
		'[?for [in \$i [\$range 1 3]] [par 4] [yield \$i]]',
		'[?for [in \$i [\$range 1 3]] [par max] [yield \$i]]',
		'[?for [in \$i [\$range 1 3]] [par 1] [yield \$i]]',
	] {
		canon, ok := for_comp_round_trips(src)
		assert ok, 'not a fixed point / shape moved for ${src}: ${canon}'
		assert canon == src, 'the width was not kept: ${src} -> ${canon}'
	}
}

fn test_cx_fmt_formats_a_par_width_as_written() {
	fmt_as_written('[?for [in \$i [\$range 1 3]] [par 4] [yield \$i]]')
	fmt_as_written('[?for [in \$i [\$range 1 3]] [par max] [yield \$i]]')
}

fn test_a_clause_after_the_yield_keeps_its_place() {
	for clause in ['[par]', '[par 4]', '[par max]', '[lazy]', '[ordered]', '[fail-fast]'] {
		src := '[?for [in \$i [\$range 1 3]] [yield \$i] ${clause}]'
		canon, ok := for_comp_round_trips(src)
		assert ok, 'not a fixed point / shape moved for ${src}: ${canon}'
		assert canon == src, 'the clause moved: ${src} -> ${canon}'
	}
}

fn test_cx_fmt_formats_a_clause_after_the_yield_as_written() {
	for clause in ['[par]', '[par 4]', '[par max]', '[lazy]', '[ordered]', '[fail-fast]'] {
		fmt_as_written('[?for [in \$i [\$range 1 3]] [yield \$i] ${clause}]')
	}
	// §7.3's own spelling, and a modifier on either side of the yield at once.
	fmt_as_written('[?for [in \$t \$tasks] [yield [run \$t]] [par 8]]')
	fmt_as_written('[?for [in \$i [\$range 1 9]] [ordered] [yield \$i] [par max]]')
}

// The same clause before and after the yield are two spellings, not one: the
// fingerprint tells them apart, so neither can be rewritten into the other.
fn test_the_clause_place_is_part_of_the_program_shape() {
	before := parse_program('[?for [in \$i [\$range 1 3]] [par] [yield \$i]]') or { panic(err) }
	after := parse_program('[?for [in \$i [\$range 1 3]] [yield \$i] [par]]') or { panic(err) }
	assert prog_shape_of(before) != prog_shape_of(after)
}

// The control that already worked: a modifier before the yield, with no width.
fn test_a_bare_par_before_the_yield_still_formats() {
	fmt_as_written('[?for [in \$i [\$range 1 3]] [par] [yield \$i]]')
	fmt_as_written('[?for [in \$i [\$range 1 3]] [lazy] [yield \$i]]')
}
