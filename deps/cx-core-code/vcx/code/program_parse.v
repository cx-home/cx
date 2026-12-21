@[has_globals]
module code

import cx
import sync.stdatomic

// program_parse.v — the one entry for every program-text parse in this module
// (cx-home/cx-core-code#179 parser cut, piece 1). In the link kit the funnel
// calls g_program_parse / g_program_tokenize, which cx_program_parse_install
// sets: the kit's weak fill always installs it, and so does `cx build`'s fill
// (program_parse_hook_symbols) while OUT's payload carries source text. When
// the payload carries the program and its def bodies already parsed (pieces 2
// and 3), the build fill installs the hook only for a closure that parses
// program text at run time ([$cx:eval], cx:lint, a [?lib] outside the payload),
// and an executable without it links no program parser and no lexer.

// ProgramParseMode names the cx-core-data entry a parse stands for.
enum ProgramParseMode {
	plain   // cx.parse_program
	at      // cx.parse_program_at
	foreign // cx.parse_program_foreign
	run     // cx.parse_program_run
	eval    // cx.parse_program_eval
}

type ProgramParseHook = fn (source string, mode ProgramParseMode, base cx.Position) !cx.Program

type ProgramTokenizeHook = fn (source string) ![]cx.ProgramToken

// g_program_parse and g_program_tokenize are the parser and the lexer in the
// link kit, set by cx_program_parse_install; nil when OUT links neither.
__global g_program_parse = ProgramParseHook(unsafe { nil })
__global g_program_tokenize = ProgramTokenizeHook(unsafe { nil })
// g_program_parse_calls counts the program-text parses and tokenizes the
// funnel made in this process (cx-core-code#179 piece 3: a built executable
// that runs from its program image makes none for its program)
__global g_program_parse_calls = u64(0)

const program_parse_absent = 'this executable reads no program text at run time (cx build linked no program parser)'

// code_parse_program is cx.parse_program through the funnel.
fn code_parse_program(source string) !cx.Program {
	return program_parse(source, .plain, cx.Position{})
}

// code_parse_program_at is cx.parse_program_at through the funnel.
fn code_parse_program_at(source string, base cx.Position) !cx.Program {
	return program_parse(source, .at, base)
}

// code_parse_program_foreign is cx.parse_program_foreign through the funnel.
fn code_parse_program_foreign(source string) !cx.Program {
	return program_parse(source, .foreign, cx.Position{})
}

// code_parse_program_run is cx.parse_program_run through the funnel.
fn code_parse_program_run(source string) !cx.Program {
	return program_parse(source, .run, cx.Position{})
}

// code_parse_program_eval is cx.parse_program_eval through the funnel.
fn code_parse_program_eval(source string) !cx.Program {
	return program_parse(source, .eval, cx.Position{})
}

// code_tokenize is cx.tokenize through the funnel.
fn code_tokenize(source string) ![]cx.ProgramToken {
	stdatomic.add_u64(&g_program_parse_calls, 1)
	$if cx_kit ? {
		if isnil(g_program_tokenize) {
			return error(program_parse_absent)
		}
		return g_program_tokenize(source)
	} $else {
		return cx.tokenize(source)
	}
}

fn program_parse(source string, mode ProgramParseMode, base cx.Position) !cx.Program {
	// a built executable's own program, carried already parsed
	// (program_payload.v): its run reads the decoded program, not the text
	if mode == .run {
		if pp := payload_program_for(source) {
			return pp
		}
	}
	stdatomic.add_u64(&g_program_parse_calls, 1)
	t_parse := start_trace_t()
	$if cx_kit ? {
		if isnil(g_program_parse) {
			return error(program_parse_absent)
		}
		r := g_program_parse(source, mode, base)!
		start_trace_mark('program parse', '${mode}', t_parse)
		return r
	} $else {
		r := program_parse_with(source, mode, base)!
		start_trace_mark('program parse', '${mode}', t_parse)
		return r
	}
}

// program_parse_with calls the cx-core-data entry `mode` names.
fn program_parse_with(source string, mode ProgramParseMode, base cx.Position) !cx.Program {
	return match mode {
		.plain { cx.parse_program(source)! }
		.at { cx.parse_program_at(source, base)! }
		.foreign { cx.parse_program_foreign(source)! }
		.run { cx.parse_program_run(source)! }
		.eval { cx.parse_program_eval(source)! }
	}
}

fn program_tokenize_with(source string) ![]cx.ProgramToken {
	return cx.tokenize(source)!
}

// program_parse_install sets the program parse hooks: OUT's cx_code_fill calls
// it (program_parse_hook_symbols), the kit's weak fill (code_fill_every) always.
@[export: 'cx_program_parse_install']
fn program_parse_install() {
	$if cx_kit ? {
		g_program_parse = program_parse_with
		g_program_tokenize = program_tokenize_with
	}
}

// program_parse_hook_symbols answers the program parse installer for OUT's
// fill. Every closure needs it while the payload carries the program and its
// module def bodies as source text (cx-core-code#179 pieces 2 and 3 narrow it
// to a closure that parses program text at run time).
pub fn program_parse_hook_symbols() []string {
	return ['cx_program_parse_install']
}
