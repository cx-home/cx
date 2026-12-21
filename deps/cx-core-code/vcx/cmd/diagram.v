module main

import os
import code { grant_scope_install, grant_scope_root, opt_root, refuse_unenforced_grant_scope }
import cx

// `cx diagram program.cx [--format=mermaid|svg|png] [-o out.file]
//                        [--allow-subprocess]`
//
// Renders a CX program as a diagram using the reference renderer
// (Phase 4). Output goes to stdout by default; `-o PATH` writes to a
// file (recommended for SVG / PNG which are binary or contain
// markup that's hard to read in a terminal).
//
// All three formats embed the original source bytes (Mermaid
// `%%cx:<base64>%%` comment, SVG `<metadata><cx:source>` block, PNG
// tEXt chunk) so the round-trip property `reverse_parse_diagram` ↔
// `parse` produces a structurally equal AST (§11.6 gate 9).
//
// The same code path is reachable via
//   `cx eval --target=mermaid|svg|png program.cx`
// — `cx diagram` is the discoverable entry point for the visual
// surface, `cx eval --target=…` is the API-parity surface.
fn run_diagram(args []string) {
	mut format := 'mermaid'
	// code.md §10.1.4: `--direction {lr|tb}` and `--detail {full|condensed}`
	// (cx-core-code#28). '' = not given: the format's own detail suffix, or
	// the shipped default, stands.
	mut direction := ''
	mut detail := ''
	mut out_path := ''
	mut program_path := ''
	// RULED: DSC-1c (#890) — the graphviz formats demand an EXPLICIT
	// grant; this subcommand no longer grants `subprocess` to itself.
	// The vocabulary is the CLI's own (`--allow-<cap>` over
	// code.capability_names(), plus the two broad grants) — no new flag
	// shape.
	mut allow_all := false
	mut allow_common := false
	mut allow_caps := []string{}
	mut net_specs := []string{}
	mut read_roots := []string{}
	mut write_roots := []string{}
	for i := 0; i < args.len; i++ {
		a := args[i]
		if a.starts_with('--format=') {
			format = a[9..]
		} else if a == '--format' && i + 1 < args.len {
			format = args[i + 1]
			i++
		} else if a.starts_with('--direction=') || (a == '--direction' && i + 1 < args.len) {
			direction = if a == '--direction' { i++; args[i] } else { a['--direction='.len..] }
			if direction !in ['lr', 'tb'] {
				eprintln('cx diagram: --direction takes lr or tb, got `${direction}` (code.md §10.1.4)')
				exit(2)
			}
		} else if a.starts_with('--detail=') || (a == '--detail' && i + 1 < args.len) {
			detail = if a == '--detail' { i++; args[i] } else { a['--detail='.len..] }
			if detail !in ['full', 'condensed'] {
				eprintln('cx diagram: --detail takes full or condensed, got `${detail}` (code.md §10.1.4)')
				exit(2)
			}
		} else if a == '-h' || a == '--help' {
			println('Usage: cx diagram program.cx [--format=mermaid|svg|png] [--direction=lr|tb] [--detail=full|condensed] [-o out.file] [--allow-subprocess]')
			exit(0)
		} else if a == '-o' && i + 1 < args.len {
			out_path = args[i + 1]
			i++
		} else if a.starts_with('-o=') {
			out_path = a[3..]
		} else if a == '--allow-all' {
			allow_all = true
		} else if a == '--allow-common' {
			allow_common = true
		} else if a.starts_with('--allow-') {
			// A misspelled grant is an unknown flag, never a silent
			// no-grant (spec/03-approved/misc/cli.md §3.7 — same rule as `cx`).
			rest_cap := a['--allow-'.len..]
			cap_name := rest_cap.all_before('=')
			if cap_name == '' || cap_name !in code.capability_names() {
				mut grant_flags := code.capability_names().map('--allow-' + it)
				grant_flags << '--allow-common'
				grant_flags << '--allow-all'
				eprintln('cx diagram: unknown flag ${a}')
				eprintln('accepted capability grants: ${grant_flags.join(' ')}')
				exit(2)
			}
			// A scope must NARROW, never be dropped on the floor (#1059):
			// the grants whose scope the engine cannot enforce refuse the
			// suffix outright, before the program is read.
			refuse_unenforced_grant_scope('cx diagram', a, cap_name, rest_cap)
			if r := opt_root(grant_scope_root(cap_name, rest_cap, 'read')) { read_roots << r }
			if w := opt_root(grant_scope_root(cap_name, rest_cap, 'write')) { write_roots << w }
			allow_caps << cap_name
			// The net scope IS enforced — same handling as `cx` /
			// `cx eval` (main.v).
			if cap_name == 'net' && rest_cap.contains('=') {
				net_specs << rest_cap.all_after('=')
			}
		} else if !a.starts_with('-') {
			program_path = a
		} else {
			// An unknown flag is a hard error, never ignored (cx-core-code#28;
			// spec/03-approved/misc/cli.md §3.7: `--bogus=1` was accepted silently).
			eprintln('cx diagram: unknown flag ${a}')
			eprintln('Usage: cx diagram program.cx [--format=mermaid|svg|png] [--direction=lr|tb] [--detail=full|condensed] [-o out.file] [--allow-subprocess]')
			exit(2)
		}
	}
	// --detail maps onto the renderer's rungs: full is `full`, condensed the
	// `compact` rung (name and the first attributes); it overrides a
	// `:detail` suffix on --format. --direction rides as the third segment.
	if detail != '' || direction != '' {
		fbase := if i := format.index(':') { format[..i] } else { format }
		mut frung := if format.contains(':') { format.all_after(':').all_before(':') } else { '' }
		if detail == 'full' {
			frung = 'full'
		} else if detail == 'condensed' {
			frung = 'compact'
		}
		format = '${fbase}:${frung}' + if direction != '' { ':${direction}' } else { '' }
	}
	if program_path == '' {
		eprintln('cx diagram: program file required')
		eprintln('Usage: cx diagram program.cx [--format=mermaid[:min|compact|full]|svg|png] [--direction=lr|tb] [--detail=full|condensed] [-o out.file] [--allow-subprocess]')
		exit(1)
	}
	src := os.read_file(program_path) or {
		eprintln('cx diagram: read ${program_path}: ${err}')
		exit(1)
	}
	// The SVG/PNG formats render through graphviz, and after the DR-2a
	// cutover that hop is an ordinary `cx-stdlib/process` call charged
	// to `subprocess`. Under DSC-1c the caller pays for it explicitly;
	// without the grant the command REFUSES rather than quietly
	// substituting the dot-less envelope (which remains the answer for
	// `dot` being ABSENT — a granted caller on a machine with no
	// graphviz — a different condition with a different answer).
	// NOTE: security.md §2 specifies an *allowed executables*
	// constraint for this capability and the engine carries the field,
	// but the guard does not yet enforce it (consult finding C12);
	// when it does, this grant narrows to exactly `dot`.
	base_fmt := if i := format.index(':') { format[..i] } else { format }
	needs_dot := base_fmt == 'svg' || base_fmt == 'png'
	granted_subprocess := allow_all || allow_common || 'subprocess' in allow_caps
	if needs_dot && !granted_subprocess {
		eprintln('cx diagram: E_CAP_DENIED: subprocess capability required to run graphviz `dot` for the ${base_fmt} diagram format; none granted (grant via --allow-subprocess) (cx-err:CXER0271)')
		eprintln('  render it with:  cx diagram ${program_path} --format=${format} --allow-subprocess')
		eprintln('  or use --format=mermaid, which needs no capability.')
		exit(1)
	}
	if allow_all {
		code.caps_set_all()
	} else if allow_common {
		code.caps_set_common()
	} else if allow_caps.len > 0 {
		code.caps_set_list(allow_caps) or {
			eprintln('cx diagram: ${err.msg()}')
			exit(1)
		}
		if net_specs.len > 0 {
			code.caps_set_net_hosts(net_specs)
		}
		grant_scope_install(read_roots, write_roots)
	}
	out := code.eval_code('', src, format) or {
		eprintln('cx diagram: ${err.msg()}')
		exit(1)
	}
	if out_path == '' {
		print(out)
	} else {
		os.write_file(out_path, out) or {
			eprintln('cx diagram: write ${out_path}: ${err}')
			exit(1)
		}
	}
}

// run_code_tree moved to the shared Ring-0 verb layer (vcx/cli, I2) —
// RULED: CR-7. `cx.code_tree` is Ring-0 and libcx-core already exported
// `cx_code_tree`, so the sibling data CLI refusing the verb was an
// artifact-internal asymmetry, not a profile boundary. Both binaries now
// dispatch cli.run_code_tree.

// run_code_diagram — `cx code-diagram [FILE | -]` — Phase 2.10 surface
// for the auto-detecting Mermaid emitter (`flowchart TD`
// for code sources / `erDiagram` for data sources). Reads source
// from FILE; if FILE is `-` or absent, reads from stdin. Output goes
// to stdout. The C ABI export `cx_code_diagram` wraps the same V
// entry point (Phase 2.11 / Phase 7.1 wasm rebuild).
// `--view` (RULED: DGX-1; the full axis RULED: 1377-a) selects the
// SUBJECT; `--level` still selects the rung. `auto` is the shipped
// auto-detection, byte for byte; `erd` / `cfg` / `seq` force a reading;
// `effects` is the capability graph. The set is code.code_diagram_views —
// one spelling for the CLI, the wasm export and the playground.

fn run_code_diagram(args []string) {
	mut input := ''
	mut level_str := 'compact'
	mut view := 'auto'
	mut file_arg := ''
	for i := 0; i < args.len; i++ {
		a := args[i]
		if a.starts_with('--level=') {
			level_str = a[8..]
		} else if a == '--level' && i + 1 < args.len {
			level_str = args[i + 1]
			i++
		} else if a.starts_with('--view=') {
			view = a[7..]
		} else if a == '--view' && i + 1 < args.len {
			view = args[i + 1]
			i++
		} else if file_arg == '' {
			file_arg = a
		}
	}
	// An unknown --view is a HARD error naming the accepted set — the
	// misc/cli.md §3.7 posture the capability flags already take. A
	// typo must not silently render the wrong subject.
	if view !in code.code_diagram_views {
		eprintln('cx code-diagram: unknown --view=${view} (accepted: ${code.code_diagram_views.join(', ')})')
		exit(1)
	}
	if file_arg != '' && file_arg != '-' {
		input = os.read_file(file_arg) or {
			eprintln('cx code-diagram: read ${file_arg}: ${err}')
			exit(1)
		}
	} else {
		input = os.get_raw_lines_joined()
	}
	level := code.parse_code_diagram_level(level_str)
	out := code.code_diagram_with_view_level(input, view, level) or {
		eprintln('cx code-diagram: ${err.msg()}')
		exit(1)
	}
	print(out)
}
