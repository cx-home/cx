module code

import cx
import os
import runtime

// C.abort — immediate termination without flushing (spec §3.5 `abort`).
fn C.abort()

// stdlib_env.v — native primitives backing the `cx-stdlib/env` module
// (spec/03-approved/stdlib/env.md). Environment is process-global + read-only from
// CX (no setters — see spec §2); argv is parsed once against a
// declarative argspec; process metadata + std-stream handles + exit /
// abort round out the surface.
//
// Per-module ownership: this whole module's implementation (the [?def]
// source bodies in `stdlib_src_env` AND the native primitives backing
// them) lives in this one file. Registered via bundled_stdlib_source /
// bundled_stdlib_names (stdlib_bundle.v) and the stdlib_builtin chain
// (stdlib_dispatch.v).
//
// Error values are returned as `[err :code cx-err:CXERxxxx :message …]`
// element nodes built via `mk_err` (eval.v); the renderer surfaces the
// code string, which the conformance harness matches against
// `--- out_err`.
//
// NOTE on `parse-args`: the public `parse-args(spec)` parses the PROGRAM
// argv (#926, RULED: PYE-2 — code.program_argv(), the launcher-installed
// [resource, ...program-args] vector). To keep the parser deterministically
// testable, the backing primitive `env-parse-args` accepts an OPTIONAL
// second argument — an explicit argv sequence. With one arg it reads
// the program argv; with two it parses the supplied sequence. The pure
// accessors (`flag` / `positional` / `remaining` / `usage`) operate on
// the parsed-args / spec element shapes and are fully deterministic.

// stdlib_src_env lives in stdlib_bundle.v (I4: the module-loader source
// embed is DATA, profile-invariant — a pack-less artifact still serves the
// CX wrapper source; its underlying builtins refuse as undefined callables,
// the same not-in-subset class as Ring-2 names without the platform module).

// ── error codes (spec §5) ────────────────────────────────────────────

const env_err_required_missing = 'cx-err:CXER2500' // E_ENV_REQUIRED_MISSING
const env_err_unknown_flag      = 'cx-err:CXER2501' // E_ENV_UNKNOWN_FLAG
const env_err_flag_type         = 'cx-err:CXER2502' // E_ENV_FLAG_TYPE_MISMATCH
const env_err_positional_missing = 'cx-err:CXER2503' // E_ENV_POSITIONAL_MISSING
const env_err_parse_failed      = 'cx-err:CXER2504' // E_ENV_PARSE_FAILED
const env_err_keychain_unavailable = 'cx-err:CXER2505' // E_ENV_KEYCHAIN_UNAVAILABLE

// ── scalar / sequence / map / error builders ─────────────────────────

fn env_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn env_int(n i64) cx.Node {
	return cx.mk_int(n)
}

fn env_float(f f64) cx.Node {
	return cx.mk_float(f)
}

fn env_bool(b bool) cx.Node {
	return cx.mk_bool(b)
}

fn env_null() cx.Node {
	return cx.mk_null()
}

// env_empty is the absence channel: the empty node-set / empty sequence
// (`code.md` §9.1.2). An unset optional env var is "nothing here" — a pure,
// in-memory, optional read found nothing — NOT a `null` value (the §9.1.2.1
// no-conflation guard: no builtin returns `null` to mean "absent"). SAP C1.
fn env_empty() cx.Node {
	return cx.mk_element(cx.Element{ name: '__cx_seq__', items: [] })
}

fn env_seq(parts []string) cx.Node {
	mut items := []cx.Node{cap: parts.len}
	for p in parts {
		items << env_str(p)
	}
	return cx.mk_element(cx.Element{ name: '__cx_seq__', items: items })
}

fn env_seq_nodes(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{ name: '__cx_seq__', items: items })
}

// env_map builds a map value from key→value string pairs in sorted-key
// order (deterministic rendering).
fn env_map(m map[string]string) cx.Node {
	mut keys := m.keys()
	keys.sort()
	mut items := []cx.MapEntry{cap: keys.len}
	for k in keys {
		items << cx.mk_entry(k, env_str(m[k]))
	}
	return cx.mk_map(items)
}

fn env_err(err_code string, msg string) cx.Node {
	return mk_err(err_code, msg)
}

// ── argument extraction ──────────────────────────────────────────────

fn env_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	note_operand_fault('env', 'env-', 'string', n)
	return none
}

fn env_arg_int(n cx.Node) ?i64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_int() {
			return v.int_value()
		}
	}
	note_operand_fault('env', 'env-', 'int', n)
	return none
}

fn env_arg_float(n cx.Node) ?f64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_float() {
			return v.float_value()
		}
		if v.is_int() {
			return f64(v.int_value())
		}
	}
	note_operand_fault('env', 'env-', 'float', n)
	return none
}

fn env_arg_bool(n cx.Node) ?bool {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_bool() {
			return v.bool_value()
		}
	}
	note_operand_fault('env', 'env-', 'bool', n)
	return none
}

// ── value parsing (typed defaults, §3.1.1) ───────────────────────────

// env_parse_bool parses the pinned accepted set (case-insensitive):
//   true / false / 1 / 0 / yes / no / on / off
// Returns none for anything else (incl. empty string).
fn env_parse_bool(s string) ?bool {
	match s.to_lower() {
		'true', '1', 'yes', 'on' { return true }
		'false', '0', 'no', 'off' { return false }
		else { return none }
	}
}

// ── §3.1 environment variables ───────────────────────────────────────

fn env_var(name string) cx.Node {
	// §9.1.2: an unset variable is absence (empty sequence), not `null`. The
	// caller extracts with `[?else]` (getOrElse) or `var-required` for a fault.
	v := os.getenv_opt(name) or { return env_empty() }
	return env_str(v)
}

fn env_has_var(name string) cx.Node {
	if _ := os.getenv_opt(name) {
		return env_bool(true)
	}
	return env_bool(false)
}

fn env_vars() cx.Node {
	return env_map(os.environ())
}

fn env_var_or_default(name string, def string) cx.Node {
	v := os.getenv_opt(name) or { return env_str(def) }
	return env_str(v)
}

fn env_var_int(name string, def i64) cx.Node {
	v := os.getenv_opt(name) or { return env_int(def) }
	parsed := v.i64()
	// V's i64() returns 0 on un-parseable input, so re-validate the
	// round-trip: a set-but-unparseable value is an error (§3.1.1), not
	// a silent fall-back to the default.
	if parsed.str() != v.trim_space() {
		return env_err(env_err_parse_failed,
			'E_ENV_PARSE_FAILED: env var ${name}=${v} is not a valid int')
	}
	return env_int(parsed)
}

fn env_var_float(name string, def f64) cx.Node {
	v := os.getenv_opt(name) or { return env_float(def) }
	t := v.trim_space()
	if !env_float_parseable(t) {
		return env_err(env_err_parse_failed,
			'E_ENV_PARSE_FAILED: env var ${name}=${v} is not a valid float')
	}
	return env_float(t.f64())
}

// env_float_parseable validates that a string is a well-formed decimal
// float (optionally signed, with optional fraction / exponent). V's
// `.f64()` silently yields 0 on garbage, so we gate it explicitly.
fn env_float_parseable(s string) bool {
	if s == '' {
		return false
	}
	mut i := 0
	mut seen_digit := false
	mut seen_dot := false
	mut seen_exp := false
	if s[i] == `+` || s[i] == `-` {
		i++
	}
	for i < s.len {
		c := s[i]
		if c >= `0` && c <= `9` {
			seen_digit = true
			i++
		} else if c == `.` && !seen_dot && !seen_exp {
			seen_dot = true
			i++
		} else if (c == `e` || c == `E`) && !seen_exp && seen_digit {
			seen_exp = true
			i++
			if i < s.len && (s[i] == `+` || s[i] == `-`) {
				i++
			}
			// require at least one digit in the exponent
			if i >= s.len || !(s[i] >= `0` && s[i] <= `9`) {
				return false
			}
		} else {
			return false
		}
	}
	return seen_digit
}

fn env_var_bool(name string, def bool) cx.Node {
	v := os.getenv_opt(name) or { return env_bool(def) }
	b := env_parse_bool(v) or {
		return env_err(env_err_parse_failed,
			'E_ENV_PARSE_FAILED: env var ${name}=${v} is not a valid bool')
	}
	return env_bool(b)
}

fn env_var_required(name string) cx.Node {
	v := os.getenv_opt(name) or {
		return env_err(env_err_required_missing,
			'E_ENV_REQUIRED_MISSING: required env var ${name} is not set')
	}
	return env_str(v)
}

// ── §3.3 process metadata ────────────────────────────────────────────

fn env_pid() cx.Node {
	return env_int(i64(os.getpid()))
}

fn env_ppid() cx.Node {
	return env_int(i64(os.getppid()))
}

fn env_executable_path() cx.Node {
	return env_str(os.executable())
}

fn env_cwd() cx.Node {
	return env_str(os.getwd())
}

fn env_hostname() cx.Node {
	h := os.hostname() or { return env_str('') }
	return env_str(h)
}

fn env_username() cx.Node {
	// cx-home/cx-core-code#151: the effective user (getpwuid(geteuid()), `id -un`),
	// not getlogin(3)'s session login name (os_user_names.v).
	return env_str(os_effective_user_name())
}

fn env_os_name() cx.Node {
	return env_str(os.user_os())
}

fn env_os_arch() cx.Node {
	mut a := 'unknown'
	$if amd64 {
		a = 'amd64'
	}
	$if arm64 {
		a = 'arm64'
	}
	$if i386 {
		a = 'x86'
	}
	$if arm32 {
		a = 'arm'
	}
	return env_str(a)
}

fn env_cpu_count() cx.Node {
	return env_int(i64(runtime.nr_cpus()))
}

// ── §3.4 standard streams ────────────────────────────────────────────
//
// Handle elements carry `fd` + `name` as ATTRIBUTES (data has
// no slots; scalar fields are attributes) so cx-stdlib/io can dispatch on
// them. The handle shape is `[std-stream name=<n> fd=<n>]`; actual
// reading/writing lives in cx-stdlib/io. Reads use `@name` / `@fd`.

fn env_std_handle(name string, fd i64) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'std-stream'
		attrs: [
			cx.new_attribute('name', cx.sv_of(name), cx.AttributeMeta{}),
			cx.new_attribute('fd', cx.sv_of(fd), cx.AttributeMeta{
				data_type: ?string('int')
			}),
		]
	})
}

// env_write_line is the fd-1 LINE-OUT (env.md §3.4; RULED: 1316-c2). It is
// capability-free by the same reasoning that leaves `log`'s emitters ungated
// on fd 2 (`log_emit`, stdlib_log_notd_cx_no_pack_log.v): stdout is the
// invocation's ANSWER channel, not the filesystem, and writing to it is the
// same effect as returning a value. `write` gates named paths other
// principals can reach; a standard stream is not one.
//
// It takes NO handle, which is the whole point — the stream it reaches is a
// property of the NAME, so a reader of the source can still tell statically
// which effect points a program touches (security.md §2.1's per-call-derived
// set stays at three prims). The gate exemption is not written here: the
// name is in `env_uncapped_prims`, which IS the list the cap_guard fence at
// the top of `env_stdlib_builtin` consults, so spec and live guard cannot
// drift apart.
//
// The flush is load-bearing. The reason this primitive exists is LIVENESS —
// a long-running program's line must be visible when it happens, not when
// the process exits — and V's stdout is block-buffered when fd 1 is not a
// terminal, which is exactly the redirected-to-a-file case an operator
// tails. `io-write-line` flushes std handles for the same reason
// (stdlib_io_notd_cx_no_pack_io.v).
fn env_write_line(text string) cx.Node {
	print(text + '\n')
	os.flush()
	return cx.mk_null()
}

// env_write_error_line is write-line's fd-2 twin (cx-core-code#201): the
// invocation's own diagnostic stream, ungated as log's fd-2 emitters are.
fn env_write_error_line(text string) cx.Node {
	os.flush()
	eprint(text + '\n')
	os.stderr().flush()
	return cx.mk_null()
}

// ── §3.5 process termination ─────────────────────────────────────────
//
// `exit` / `abort` terminate the host process. Inside the conformance
// harness this would tear down the test runner, so the conformance
// fixtures intentionally do NOT exercise the terminating path; the
// surface is present and dispatches to the real syscalls in production.

fn env_exit(exit_code i64) cx.Node {
	// Flush pending I/O before terminating (env.md §3.5): C.exit flushes
	// stdout, but stderr is flushed explicitly here so a "print report,
	// then exit N" CLI never loses buffered output on either stream.
	// The training run of `cx build --native` signs the top-level form this
	// exit ends before the process goes (cx-private#1934 family D, ruling TOP-R2)
	if native_train {
		native_top_sign_pending()
	}
	os.flush()
	os.stderr().flush()
	exit(int(exit_code))
	return env_null()
}

fn env_abort() cx.Node {
	os.flush()
	C.abort()
	return env_null()
}

// ── §3.2 argv + argspec parsing ──────────────────────────────────────

// FlagSpec / PositionalSpec mirror the declarative argspec element
// (§2): [argspec [flag :name … :short … :type … :default … :required …]
//                [positional :name … :type … :required …]].
struct FlagSpec {
	name     string
	short    string
	typ      string // bool / int / float / string
	default  cx.Node // optional declared default (env_null when absent)
	has_def  bool
	required bool
}

struct PositionalSpec {
	name     string
	typ      string
	required bool
}

struct ArgSpec {
mut:
	flags         []FlagSpec
	positionals   []PositionalSpec
	allow_unknown bool
}

// env_slot_node returns the value node of an argspec field. 
// scalar fields are ATTRIBUTES (`[flag name='x' short='v' type='bool']`),
// so the attribute is read first; a legacy `:label` slot child is the
// transitional fallback until all argspec fixtures migrate to attribute
// form. (Despite the name, this reads an attribute when present.)
fn env_slot_node(el cx.Element, label string) ?cx.Node {
	if sv := el.attr_val(label) {
		return cx.mk_scalar_node(cx.ScalarNode{ value: sv })
	}
	target := '${slot_child_prefix}${label}'
	for it in el.items {
		if it.is_element() {
			it_el := it.element()
			if it_el.name == target {
				if it_el.items.len > 0 {
					return it_el.items[0]
				}
				return none
			}
		}
	}
	return none
}

// env_node_word extracts a bareword from a node: a string scalar, an
// atom scalar (`:NAME`), or a bare identifier (AliasNode). Argspec
// modifiers like `:type int` / `:type bool` arrive as bare identifiers,
// while `:name "verbose"` arrives as a quoted string — both must read
// as their textual form.
fn env_node_word(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value()
		}
	}
	if n.is_alias_node() {
		n_al := n.alias_node()
		return n_al.name
	}
	if n.is_text_node() {
		n_txt := n.text_node()
		return n_txt.value
	}
	return none
}

// env_slot_str reads a textual `:label` slot (string / atom / bareword).
fn env_slot_str(el cx.Element, label string) ?string {
	n := env_slot_node(el, label) or { return none }
	return env_node_word(n)
}

// env_slot_bool reads a bool-valued `:label` slot (defaults to `false`
// when absent or non-bool).
fn env_slot_bool(el cx.Element, label string) bool {
	n := env_slot_node(el, label) or { return false }
	return env_arg_bool(n) or { false }
}

// env_build_spec parses the argspec element into an ArgSpec.
fn env_build_spec(spec cx.Node) ?ArgSpec {
	if !spec.is_element() {
		return none
	}
	el := spec.element()
	mut out := ArgSpec{
		allow_unknown: env_slot_bool(el, 'allow-unknown')
	}
	for it in el.items {
		if !it.is_element() {
			continue
		}
		child := it.element()
		// skip slot children (e.g. :allow-unknown) on the argspec head
		if child.name.starts_with(slot_child_prefix) {
			continue
		}
		match child.name {
			'flag' {
				nm := env_slot_str(child, 'name') or { continue }
				short := env_slot_str(child, 'short') or { '' }
				typ := env_slot_str(child, 'type') or { 'string' }
				mut has_def := false
				mut def := env_null()
				if dn := env_slot_node(child, 'default') {
					has_def = true
					def = dn
				}
				out.flags << FlagSpec{
					name:     nm
					short:    short
					typ:      typ
					default:  def
					has_def:  has_def
					required: env_slot_bool(child, 'required')
				}
			}
			'positional' {
				nm := env_slot_str(child, 'name') or { continue }
				typ := env_slot_str(child, 'type') or { 'string' }
				out.positionals << PositionalSpec{
					name:     nm
					typ:      typ
					required: env_slot_bool(child, 'required')
				}
			}
			else {}
		}
	}
	return out
}

// env_find_flag locates a flag spec by long name.
fn env_find_flag_by_name(spec ArgSpec, name string) ?FlagSpec {
	for f in spec.flags {
		if f.name == name {
			return f
		}
	}
	return none
}

// env_find_flag_by_short locates a flag spec by short name.
fn env_find_flag_by_short(spec ArgSpec, short string) ?FlagSpec {
	if short == '' {
		return none
	}
	for f in spec.flags {
		if f.short == short {
			return f
		}
	}
	return none
}

// env_coerce coerces a raw string flag/positional value to the declared
// type. Returns an err-value (CXER2502) on a mismatch.
fn env_coerce(typ string, raw string) cx.Node {
	match typ {
		'int' {
			t := raw.trim_space()
			parsed := t.i64()
			if parsed.str() != t {
				return env_err(env_err_flag_type,
					'E_ENV_FLAG_TYPE_MISMATCH: ${raw} is not a valid int')
			}
			return env_int(parsed)
		}
		'float' {
			t := raw.trim_space()
			if !env_float_parseable(t) {
				return env_err(env_err_flag_type,
					'E_ENV_FLAG_TYPE_MISMATCH: ${raw} is not a valid float')
			}
			return env_float(t.f64())
		}
		'bool' {
			b := env_parse_bool(raw) or {
				return env_err(env_err_flag_type,
					'E_ENV_FLAG_TYPE_MISMATCH: ${raw} is not a valid bool')
			}
			return env_bool(b)
		}
		else {
			// string (and any unknown declared type → string passthrough)
			return env_str(raw)
		}
	}
}

// env_parse_argv runs the argument parser over `argv` (argv[0] is the
// program name / executable path and is NOT consumed as a flag or
// positional). Returns the parsed-args element
//   [args [flags …] [positional [sequence …]] [unparsed [sequence …]]]
// or an err-value on the first parse error.
fn env_parse_argv(spec ArgSpec, argv []string) cx.Node {
	mut flag_vals := map[string]cx.Node{}
	mut positionals := []string{}
	mut i := 1 // skip argv[0]
	mut flags_done := false
	for i < argv.len {
		tok := argv[i]
		if flags_done {
			positionals << tok
			i++
			continue
		}
		if tok == '--' {
			flags_done = true
			i++
			continue
		}
		if tok.starts_with('--') {
			// long flag: --name or --name=value
			body := tok[2..]
			mut name := body
			mut inline_val := ''
			mut has_inline := false
			if eq := body.index('=') {
				name = body[..eq]
				inline_val = body[eq + 1..]
				has_inline = true
			}
			fspec := env_find_flag_by_name(spec, name) or {
				if spec.allow_unknown {
					i++
					continue
				}
				return env_err(env_err_unknown_flag,
					'E_ENV_UNKNOWN_FLAG: --${name}')
			}
			if fspec.typ == 'bool' && !has_inline {
				flag_vals[fspec.name] = env_bool(true)
				i++
				continue
			}
			mut raw := ''
			if has_inline {
				raw = inline_val
			} else {
				if i + 1 >= argv.len {
					return env_err(env_err_flag_type,
						'E_ENV_FLAG_TYPE_MISMATCH: --${name} requires a value')
				}
				raw = argv[i + 1]
				i++
			}
			coerced := env_coerce(fspec.typ, raw)
			if is_err_value(coerced) {
				return coerced
			}
			flag_vals[fspec.name] = coerced
			i++
			continue
		}
		if tok.starts_with('-') && tok.len > 1 {
			// short flag(s): clustering (-vn 10 == -v -n 10). The last
			// flag in a cluster may take the following arg as its value.
			cluster := tok[1..]
			mut ci := 0
			mut consumed_next := false
			for ci < cluster.len {
				short := cluster[ci..ci + 1]
				fspec := env_find_flag_by_short(spec, short) or {
					if spec.allow_unknown {
						ci++
						continue
					}
					return env_err(env_err_unknown_flag,
						'E_ENV_UNKNOWN_FLAG: -${short}')
				}
				if fspec.typ == 'bool' {
					flag_vals[fspec.name] = env_bool(true)
					ci++
					continue
				}
				// value-taking short flag: rest of the cluster (if any) is
				// the inline value, else the next argv token.
				mut raw := ''
				if ci + 1 < cluster.len {
					raw = cluster[ci + 1..]
					ci = cluster.len
				} else {
					if i + 1 >= argv.len {
						return env_err(env_err_flag_type,
							'E_ENV_FLAG_TYPE_MISMATCH: -${short} requires a value')
					}
					raw = argv[i + 1]
					consumed_next = true
					ci = cluster.len
				}
				coerced := env_coerce(fspec.typ, raw)
				if is_err_value(coerced) {
					return coerced
				}
				flag_vals[fspec.name] = coerced
			}
			if consumed_next {
				i++
			}
			i++
			continue
		}
		// bare positional
		positionals << tok
		i++
	}

	// Apply declared flag defaults for flags not supplied.
	for f in spec.flags {
		if f.name in flag_vals {
			continue
		}
		if f.required {
			return env_err(env_err_required_missing,
				'E_ENV_REQUIRED_MISSING: required flag --${f.name} not supplied')
		}
		if f.has_def {
			flag_vals[f.name] = f.default
		} else if f.typ == 'bool' {
			// bool flags default to false when unspecified
			flag_vals[f.name] = env_bool(false)
		}
	}

	// Bind declared positionals in order; surplus go to `remaining`.
	mut pos_named := map[string]cx.Node{}
	mut remaining := []string{}
	for idx, pspec in spec.positionals {
		if idx < positionals.len {
			coerced := env_coerce(pspec.typ, positionals[idx])
			if is_err_value(coerced) {
				return coerced
			}
			pos_named[pspec.name] = coerced
		} else if pspec.required {
			return env_err(env_err_positional_missing,
				'E_ENV_POSITIONAL_MISSING: required positional ${pspec.name} not supplied')
		}
	}
	if positionals.len > spec.positionals.len {
		for k in spec.positionals.len .. positionals.len {
			remaining << positionals[k]
		}
	}

	// Assemble the parsed-args element.
	mut flags_items := []cx.Node{}
	mut fkeys := flag_vals.keys()
	fkeys.sort()
	for k in fkeys {
		fv := flag_vals[k] or { env_null() }
		flags_items << cx.mk_element(cx.Element{ name: k, items: [fv] })
	}
	mut pos_items := []cx.Node{}
	mut pkeys := pos_named.keys()
	pkeys.sort()
	for k in pkeys {
		pv := pos_named[k] or { env_null() }
		pos_items << cx.mk_element(cx.Element{ name: k, items: [pv] })
	}
	return cx.mk_element(cx.Element{
		name:  'args'
		items: [
			cx.mk_element(cx.Element{ name: 'flags', items: flags_items }),
			cx.mk_element(cx.Element{ name: 'positional', items: pos_items }),
			cx.mk_element(cx.Element{ name: 'remaining', items: [env_seq(remaining)] }),
		]
	})
}

// env_parse_args is the primitive behind `parse-args`. With one arg
// (the spec) it parses the PROGRAM argv (#926, RULED: PYE-2 — the
// launcher-installed [resource, ...program-args] vector, never cx's own
// flags); with a second arg (an explicit argv sequence) it parses that —
// used by the deterministic conformance fixtures.
fn env_parse_args(args []cx.Node) ?cx.Node {
	if args.len == 0 {
		return none
	}
	spec := env_build_spec(args[0]) or { return none }
	mut argv := []string{}
	if args.len >= 2 {
		a1 := arr_marker_view(args[1]) // cx-examples#249
		if a1.is_element() {
			seq := a1.element()
			if seq.name == '__cx_seq__' || seq.name == '__cx_arr__' {
				for it in seq.items {
					argv << env_arg_str(it) or { return none }
				}
			}
		}
	} else {
		argv = program_argv()
	}
	return env_parse_argv(spec, argv)
}

// env_child_named returns the body node of the first child element named
// `name` of `el`, or none.
fn env_child_named(el cx.Element, name string) ?cx.Element {
	for it in el.items {
		if it.is_element() {
			it_el := it.element()
			if it_el.name == name {
				return *it.element()
			}
		}
	}
	return none
}

// env_flag reads a parsed flag value by name from a parsed-args element.
fn env_flag(parsed cx.Node, name string) cx.Node {
	if !parsed.is_element() {
		return env_null()
	}
	el := parsed.element()
	flags := env_child_named(el, 'flags') or { return env_null() }
	entry := env_child_named(flags, name) or { return env_null() }
	if entry.items.len > 0 {
		return entry.items[0]
	}
	return env_null()
}

// env_positional reads a parsed positional value by spec name.
fn env_positional(parsed cx.Node, name string) cx.Node {
	if !parsed.is_element() {
		return env_null()
	}
	el := parsed.element()
	pos := env_child_named(el, 'positional') or { return env_null() }
	entry := env_child_named(pos, name) or { return env_null() }
	if entry.items.len > 0 {
		return entry.items[0]
	}
	return env_null()
}

// env_remaining returns the `remaining` sequence of a parsed-args
// element.
fn env_remaining(parsed cx.Node) cx.Node {
	if !parsed.is_element() {
		return env_seq([])
	}
	el := parsed.element()
	rem := env_child_named(el, 'remaining') or { return env_seq([]) }
	if rem.items.len > 0 {
		inner := rem.items[0]
		if inner.is_element() {
			inner_el := inner.element()
			return env_seq_nodes(inner_el.items.clone())
		}
	}
	return env_seq([])
}

// env_usage renders a human-readable usage string from the argspec.
fn env_usage(spec cx.Node) cx.Node {
	parsed := env_build_spec(spec) or {
		return env_str('usage: <program>')
	}
	mut sb := []string{}
	sb << 'usage: <program>'
	for f in parsed.flags {
		mut tok := '--${f.name}'
		if f.short != '' {
			tok = '-${f.short}/${tok}'
		}
		if f.typ != 'bool' {
			tok += ' <${f.typ}>'
		}
		if f.required {
			sb << tok
		} else {
			sb << '[${tok}]'
		}
	}
	for p in parsed.positionals {
		if p.required {
			sb << '<${p.name}>'
		} else {
			sb << '[${p.name}]'
		}
	}
	return env_str(sb.join(' '))
}

// ── dispatch table ───────────────────────────────────────────────────

// env_uncapped_prims are the capability-free env primitives (spec/03-approved/stdlib/env.md
// §7 + security.md §2). Two groups, neither gated:
//   • pure transforms — OS identity + accessors over already-parsed args;
//   • ambient process basics — standard streams, process identity, argv,
//     CPU count, and process exit/abort. Per env.md §7 these are "intrinsic
//     to the running process and are never gated" (the §7 table's `(none)`
//     row). They are effectful but require no capability.
// Everything else env handles (var reads, hostname/username, cwd/exec-path)
// is gated — `env` or `read` — and raises CXER0271 when the grant is absent.
// `parse-args` reads the process argument vector (os.args) and then parses
// purely; argv itself is in the §7 `(none)` row, so parse-args is uncapped
// too (gating it behind `env` would deny a CLI parsing its own argv).
// env_uncapped_prims lives in effect_alignment.v — I4: profile-invariant
// purity data, outside this `-d cx_no_pack_env`-gated file.

// env_read_prims are the env names gated under `read` rather than `env`:
// cwd / executable-path disclose filesystem layout (env.md §7 `read` row),
// not environment/identity, so they charge the filesystem-read capability.
const env_read_prims = ['env-cwd', 'env-executable-path']

// The env names gated under `keychain` are `keychain_env_prims`
// (effect_alignment.v, always compiled — env.md §3.6, §7): the OS keychain
// holds credentials, so reading it is its own grant, never `env` and never
// `subprocess` — the platform tool the read runs is an implementation detail
// of the effect point, not a process the program spawns.
// env_keychain_hook.tool replaces the platform keychain tool's path. Only
// V tests set it (a stand-in tool on a temp path), so a test reads a known
// item without touching the user's keychain; no CX surface, flag or
// environment variable reaches it.
struct EnvKeychainHook {
mut:
	tool string
}

const env_keychain_hook = &EnvKeychainHook{}

// env_keychain_set_tool installs (or, with '', clears) the stand-in reader.
fn env_keychain_set_tool(path string) {
	mut h := unsafe { env_keychain_hook }
	h.tool = path
}

// env_keychain_tool answers the absolute path of the platform's keychain
// reader and the argv that reads one generic-password item: macOS's
// `/usr/bin/security find-generic-password -s SERVICE -a ACCOUNT -w`, and on
// Linux the Secret Service's `secret-tool lookup service SERVICE account
// ACCOUNT`. The tool is found by absolute path only, never through PATH.
fn env_keychain_tool(service string, account string) (string, []string) {
	mut exe := ''
	mut argv := []string{}
	$if macos {
		exe = '/usr/bin/security'
		argv = ['find-generic-password', '-s', service, '-a', account, '-w']
	} $else {
		for cand in ['/usr/bin/secret-tool', '/usr/local/bin/secret-tool', '/bin/secret-tool'] {
			if os.is_file(cand) {
				exe = cand
				break
			}
		}
		if exe == '' {
			exe = '/usr/bin/secret-tool'
		}
		argv = ['lookup', 'service', service, 'account', account]
	}
	if env_keychain_hook.tool != '' {
		exe = env_keychain_hook.tool
	}
	return exe, argv
}

// env_keychain_read reads ONE generic-password item of the OS keychain —
// the item whose service is SERVICE and whose account is ACCOUNT (env.md
// §3.6). It answers the value as a string; the empty sequence when the
// keychain holds no such item (absence, as `var` signals it); and
// CXER2505 E_ENV_KEYCHAIN_UNAVAILABLE when the keychain cannot be asked —
// no reader on this platform, a locked keychain, no Secret Service session,
// or any other failure of the reader. The error never carries the value or
// the reader's output, only its exit status.
fn env_keychain_read(service string, account string) cx.Node {
	if service == '' || account == '' {
		return env_err('cx-err:CXER0100', 'E_ARG: env:keychain-read takes a non-empty service and account (env.md §3.6)')
	}
	exe, argv := env_keychain_tool(service, account)
	if !os.is_file(exe) {
		return env_err(env_err_keychain_unavailable, 'E_ENV_KEYCHAIN_UNAVAILABLE: no keychain reader at ${exe} on this platform (macOS: /usr/bin/security; Linux: secret-tool from libsecret) — the keychain item ${service}/${account} was not read (env.md §3.6)')
	}
	mut p := os.new_process(exe)
	p.set_args(argv)
	p.set_redirect_stdio()
	p.run()
	out := p.stdout_slurp()
	_ := p.stderr_slurp()
	p.wait()
	status := p.code
	p.close()
	value := if out.ends_with('\n') { out[..out.len - 1] } else { out }
	$if macos {
		if status == 0 {
			return env_str(value)
		}
		// errSecItemNotFound: `security` exits 44 when no item matches.
		if status == 44 {
			return env_empty()
		}
	} $else {
		if status == 0 && value != '' {
			return env_str(value)
		}
		// secret-tool exits 1 with nothing on stdout when no item matches.
		if status == 1 && out == '' {
			return env_empty()
		}
	}
	return env_err(env_err_keychain_unavailable, 'E_ENV_KEYCHAIN_UNAVAILABLE: the keychain reader ${exe} exited ${status} reading the item ${service}/${account} — locked, unreachable or refused; nothing was read (env.md §3.6)')
}

fn env_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	// Capability gate (security.md §4): fail-closed BEFORE any arg/type
	// handling, but only for names this module actually owns (an unknown
	// name must fall through to the next module, not deny). Per env.md §7
	// the charged capability is `read` for filesystem-layout disclosure
	// (cwd / executable-path) and `env` for everything else gated.
	if name.starts_with('env-') && name !in env_uncapped_prims {
		cap := if name in env_read_prims {
			'read'
		} else if name in keychain_env_prims {
			'keychain'
		} else {
			'env'
		}
		if d := cap_guard(cap, name) {
			return d
		}
		// The two `read` names disclose a PATH — the working directory and
		// this executable — so the granted read roots judge that path, the
		// same way they judge an io read (RULED: 1061-a (5)). A scoped run
		// outside the working tree no longer learns where it is standing.
		if name in env_read_prims {
			cand := if name == 'env-cwd' { os.getwd() } else { os.executable() }
			if d := caps_path_guard('read', cand) {
				return d
			}
		}
	}
	match name {
		// §3.1 environment variables
		'env-var' {
			nm := env_arg_str(args[0]) or { return none }
			return env_var(nm)
		}
		'env-has-var' {
			nm := env_arg_str(args[0]) or { return none }
			return env_has_var(nm)
		}
		'env-vars' {
			return env_vars()
		}
		'env-var-or-default' {
			nm := env_arg_str(args[0]) or { return none }
			def := env_arg_str(args[1]) or { return none }
			return env_var_or_default(nm, def)
		}
		'env-var-int' {
			nm := env_arg_str(args[0]) or { return none }
			def := env_arg_int(args[1]) or { return none }
			return env_var_int(nm, def)
		}
		'env-var-float' {
			nm := env_arg_str(args[0]) or { return none }
			def := env_arg_float(args[1]) or { return none }
			return env_var_float(nm, def)
		}
		'env-var-bool' {
			nm := env_arg_str(args[0]) or { return none }
			def := env_arg_bool(args[1]) or { return none }
			return env_var_bool(nm, def)
		}
		'env-var-required' {
			nm := env_arg_str(args[0]) or { return none }
			return env_var_required(nm)
		}
		// §3.2 command-line arguments (#926, RULED: PYE-2/PYE-3): the
		// PROGRAM argv installed by the launcher ([resource,
		// ...program-args] — sys.argv shape), never cx's own flags.
		// Ungated (PYE-3) — see program_argv.v.
		'env-argv' {
			return env_seq(program_argv())
		}
		'env-parse-args' {
			return env_parse_args(args)
		}
		'env-flag' {
			nm := env_arg_str(args[1]) or { return none }
			return env_flag(args[0], nm)
		}
		'env-positional' {
			nm := env_arg_str(args[1]) or { return none }
			return env_positional(args[0], nm)
		}
		'env-remaining' {
			return env_remaining(args[0])
		}
		'env-usage' {
			return env_usage(args[0])
		}
		// §3.3 process metadata
		'env-pid' {
			return env_pid()
		}
		'env-ppid' {
			return env_ppid()
		}
		'env-executable-path' {
			return env_executable_path()
		}
		'env-cwd' {
			return env_cwd()
		}
		'env-hostname' {
			return env_hostname()
		}
		'env-username' {
			return env_username()
		}
		// §3.6 the OS keychain (cx-platform-secrets#2: the custody ladder's
		// keychain rung reads through this one primitive)
		'env-keychain-read' {
			service := env_arg_str(args[0]) or { return none }
			account := env_arg_str(args[1]) or { return none }
			return env_keychain_read(service, account)
		}
		'env-os-name' {
			return env_os_name()
		}
		'env-os-arch' {
			return env_os_arch()
		}
		'env-cpu-count' {
			return env_cpu_count()
		}
		// §3.4 standard streams
		'env-stdin' {
			return env_std_handle('stdin', 0)
		}
		'env-stdout' {
			return env_std_handle('stdout', 1)
		}
		'env-stderr' {
			return env_std_handle('stderr', 2)
		}
		'env-write-line' {
			text := env_arg_str(args[0]) or { return none }
			return env_write_line(text)
		}
		'env-write-error-line' {
			text := env_arg_str(args[0]) or { return none }
			return env_write_error_line(text)
		}
		// §3.5 process termination
		'env-on-signal' {
			return signal_trap_register(args)
		}
		'env-exit' {
			exit_code := env_arg_int(args[0]) or { return none }
			return env_exit(exit_code)
		}
		'env-abort' {
			return env_abort()
		}
		else {
			return none
		}
	}
}
