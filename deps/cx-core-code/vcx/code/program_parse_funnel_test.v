module code

import os

// program_parse_funnel_test.v — cx-home/cx-core-code#179 parser cut, piece 1:
// every program-text parse in this module goes through one funnel
// (program_parse.v), which in the link kit calls a hook that `cx build`'s fill
// installs (cx_program_parse_install). With one entry, an executable whose
// closure never parses program text at run time can link no program parser
// and no lexer once its payload carries the program already parsed (pieces 2
// and 3). Pieces 2 and 3 narrow when the fill installs the hook.

const program_parse_entries = ['cx.parse_program(', 'cx.parse_program_at(',
	'cx.parse_program_foreign(', 'cx.parse_program_run(', 'cx.parse_program_eval(', 'cx.tokenize(',
	'cx.tokenize_with_comments(']

fn test_every_program_text_parse_in_code_goes_through_the_funnel() {
	dir := os.dir(@FILE)
	mut direct := []string{}
	for f in os.ls(dir) or { panic(err) } {
		if !f.ends_with('.v') || f.ends_with('_test.v') || f == 'program_parse.v' {
			continue
		}
		lines := os.read_lines(os.join_path(dir, f)) or { panic(err) }
		for i, line in lines {
			code_part := line.all_before('//')
			for e in program_parse_entries {
				if code_part.contains(e) {
					direct << '${f}:${i + 1}: ${e}'
				}
			}
		}
	}
	assert direct.len == 0, 'program-text parses outside program_parse.v (${direct.len}): ${direct}'
}

fn test_the_kit_fill_and_the_build_fill_install_the_program_parse_hook() {
	dir := os.dir(@FILE)
	funnel := os.read_file(os.join_path(dir, 'program_parse.v')) or { '' }
	assert funnel.contains("@[export: 'cx_program_parse_install']"), 'program_parse.v exports no cx_program_parse_install'
	slots := os.read_file(os.join_path(dir, 'stdlib_slots.v')) or { panic(err) }
	every := slots.all_after('fn code_fill_every()').all_before('\n}\n')
	assert every.contains('program_parse_install()'), "the kit's weak fill does not install the program parse hook"
	build := os.read_file(os.join_path(dir, '..', 'cmd', 'build_verb.v')) or { panic(err) }
	assert build.contains('code.program_parse_hook_symbols('), "cx build's fill does not name the program parse installer"
}
