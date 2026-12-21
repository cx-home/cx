module platform_sources

import code
import os
import encoding.base64

// shell_verb_d_cx_platform.v — `cx shell` (cx-platform-shell#5;
// deps/cx-platform-shell/spec/03-approved/platform/shell.md §6.2, §6.5; RULED: D73a).
//
// cx-platform-shell is a package repository: it ships CX (x/shell.cx) and no
// V module, so the front door that composes it registers its source above and
// its verb here, through code's CLI verb registry, exactly as a product's own
// init() registers store-serve or fabric-serve. cmd's absent_platform_verbs
// names `shell`, so a profile without the platform refuses the word by name.
//
// The handler holds no shell logic: it runs THIS cx on the module's own
// `[$sh:main WORDS {cx, grants}]` with the --allow-* flags the caller gave
// before the words (default --allow-read --allow-env --allow-subprocess), so
// the shell — and every feature verb it runs in a child — has no grant the
// caller did not give (shell.md §5.4). The words travel base64-encoded, so no
// argument is ever read as CX source. Platform builds only (the suffix).

const shell_help = [
	'Usage: cx shell [--allow-*]... [status | tools | mcp | serve --url HOST:PORT [--store URL] | FEATURE VERB [ARG...]] [--bundle FILE] [--root DIR]',
	'',
	'The cx shell (cx-platform/shell): reads the bundle (--bundle, else the',
	'nearest shell.xap.cxd, else the built-in edition bundle), verifies every',
	'pinned feature against the registry CX_REGISTRY binds, and answers:',
	'  status                the workspace document (the default)',
	'  tools                 the MCP projection of the loaded features',
	'  mcp                   the MCP server over stdio (a tools/call proposes, never runs)',
	'  serve                 the bundle over HTTP through the xap host',
	'  FEATURE VERB [ARG...] one feature verb, run in a child cx',
	'Grants: the --allow-* flags given before the words (default --allow-read',
	'--allow-env --allow-subprocess); a feature verb never gets more.',
]

fn shell_cli_verb_register() {
	code.register_cli_verb(code.CliVerb{
		name:    'shell'
		summary: 'Run the cx shell: one host, features by pin, three ways in.'
		help:    shell_help
		run:     run_shell
	}) or { panic(err) }
}

// shell_program — the program the handler runs: the shell's main over the
// words, told which cx to run a verb in and which grants it was given.
fn shell_program(words []string, grants []string) string {
	enc := words.map('"${base64.encode_str(it)}"')
	ws := if enc.len == 0 { '()' } else { '(${enc.join(', ')},)' }
	gs := '(${grants.map("'${it}'").join(', ')},)'
	return "[?lib 'cx-platform/shell' as=sh]\n[?lib 'cx-stdlib/env' as=env]\n[?lib 'cx-stdlib/bytes' as=bytes]\n" +
		'[\$env:exit [\$sh:main [?for [in \$w ${ws}] [yield [\$bytes:to-string-utf8 [\$bytes:from-base64 \$w]]]] {cx: [\$env:executable-path], grants: ${gs}}]]\n'
}

fn run_shell(args []string) {
	mut grants := []string{}
	mut words := []string{}
	for a in args {
		if words.len == 0 && a.starts_with('--allow-') {
			grants << a
		} else {
			words << a
		}
	}
	if grants.len == 0 {
		grants = ['--allow-read', '--allow-env', '--allow-subprocess']
	}
	tmp := os.join_path(os.temp_dir(), 'cx-shell-${os.getpid()}.cx')
	os.write_file(tmp, shell_program(words, grants)) or {
		eprintln('cx shell: ${err}')
		exit(2)
	}
	mut p := os.new_process(os.executable())
	mut argv := grants.clone()
	argv << tmp
	p.set_args(argv)
	p.run()
	p.wait()
	code_ := p.code
	p.close()
	os.rm(tmp) or {}
	exit(code_)
}
