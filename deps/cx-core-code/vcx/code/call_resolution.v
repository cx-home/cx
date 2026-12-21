@[has_globals]
module code

import cx
import sync
import sync.stdatomic

// call_resolution.v — a call to a name that resolves to nothing refuses
// E_NO_CALLABLE whatever its arguments (cx-private#1812 gap-180, GAPS-1).
//
// THE FINDING. §9.2's err propagation ran before the callee was resolved: any
// `$`-call given an `[err]` argument answered that err, so a call to an
// invented or misspelled verb — `[$is-err $e]`, `[$kind $e]` — looked like it
// worked (it "answered" the err it was asked about). E_NO_CALLABLE is a
// RESOLUTION failure (RULED: 1192-a): the program names a function that does
// not exist, which no argument can make right, so it wins over propagation.
//
// THE RULE, as eval_call applies it. When an evaluated argument is an err and
// the call sits in the writer's own text (not a bundled module body, whose
// natives the writer cannot see), the head is checked BEFORE the err is
// answered: a head that resolves (call_name_resolves) propagates the err as
// it always did; a head that resolves to nothing goes to the ordinary
// unresolved-call tail (eval_call_undefined), which answers CXER0136 — with
// the visibility refusal, the bareword-data reading and the #536 builtin
// diagnostic exactly as an err-free call to the same name meets them.
//
// THE CHECK IS CONSERVATIVE: it answers "resolves" for every name some lane
// might own without executing anything — a binding, a closure of this frame or
// the program scope, a core builtin (the dispatchable list and the §6.5.x
// purity table), a Ring-2 verb, a qualified name whose prefix is not a loaded
// module alias (a native module surface such as `cx:parse`), a member of a
// loaded module, and a native primitive: a name some registered module body
// calls, or any name of a family a product registered. Only a name every one
// of those refuses is a name nothing can answer.
fn call_name_resolves(name string, mut env MatchEnv) bool {
	if env.bind_has(name) || name in env.closures {
		return true
	}
	if env.scope != unsafe { nil } && name in env.scope.closures {
		return true
	}
	if builtin_fn_name(name) || builtin_purity_has(name) || ring2_is_impure(name) {
		return true
	}
	if name.starts_with(builtin_escape_prefix) {
		// `$builtin:NAME` reaches the builtin chain only (gap-183): it
		// resolves exactly when NAME is a core builtin.
		bname := name[builtin_escape_prefix.len..]
		return builtin_fn_name(bname) || builtin_purity_has(bname)
	}
	if idx := name.index(':') {
		prefix := name[..idx]
		member := name[idx + 1..]
		mod := env.state.module_alias_get(prefix) or {
			// No loaded alias: a native module surface (`cx:parse`) still
			// answers, so the prefix resolves when some registered module
			// is named by it or a native family carries it — `nomod:nope`
			// names nothing.
			return native_module_prefix_known(prefix)
		}
		return mod.has_def(member) || member in mod.consts
	}
	return native_name_known(name)
}

// The tables are PROCESS-WIDE (cx-home/cx-core-code#289): they were
// `@[thread_local]` (C `__thread`, the thread's dyld TLS block), which the
// collector never scans, so a thread's tables were reachable from nothing it
// read and a collection swept their buffers while the thread still asked them.
// They are built from the seeded module table, the same on every thread: each
// is built once under g_call_tables_mu and published by its flag (stored
// RELEASE after the map, read ACQUIRE); a published map is never written again,
// so a reader takes no lock.
const g_call_tables_mu = sync.new_mutex()

__global (
	cx_native_families_built u64
	cx_native_families       map[string]bool
	cx_native_names          map[string]bool
	cx_module_tails_built    u64
	cx_module_tails          map[string]bool
)

// native_module_prefix_known reports whether `prefix` (the part of a
// qualified call head before `:`) names something a call could reach with no
// [?lib] alias: the last segment of a registered module (`cx` of
// `cx-stdlib/cx`) or a registered native family.
fn native_module_prefix_known(prefix string) bool {
	if prefix in g_stdlib_builtin_by_family {
		return true
	}
	if stdatomic.load_u64(&cx_module_tails_built) == 0 {
		g_call_tables_mu.lock()
		if stdatomic.load_u64(&cx_module_tails_built) == 0 {
			t := new_seeded_module_table()
			mut out := map[string]bool{}
			for key, _ in t.registered_sources {
				tail := if i := key.last_index('/') { key[i + 1..] } else { key }
				out[tail] = true
			}
			cx_module_tails = out.move()
			stdatomic.store_u64(&cx_module_tails_built, 1)
		}
		g_call_tables_mu.unlock()
	}
	return prefix in cx_module_tails || native_family_known(prefix + '-x')
}

// native_family_known reports whether `name` is `<family>-…` for a family a
// registered module body calls (`[$str-at …]` in strings.cx) or a product
// registered (stdlib_builtin_registry.v). The family set is read once per
// process from the seeded module table's sources — the bodies that call the
// natives — so it can never lag behind a module that gains a native. It
// answers for a module PREFIX (`str:` with no alias); a call head is
// resolved by native_name_known, by its whole name.
fn native_family_known(name string) bool {
	dash := name.index('-') or { return false }
	if dash == 0 {
		return false
	}
	family := name[..dash]
	if family in g_stdlib_builtin_by_family {
		return true
	}
	native_tables_build()
	return family in cx_native_families
}

// native_name_known reports whether the call head `name` is a native
// primitive: a name some registered module body calls (`str-at` in
// strings.cx), or any `<family>-…` of a family a product registered (its
// dispatcher owns the whole family and cannot be enumerated without running
// it). A name that merely SHARES a source-derived family's prefix — `is-xyz`,
// `str-nope`, `map-foo` — is no native: answering "resolves" for it made a
// call to an invented verb given an err answer the err (gap-180's residual,
// cx-private#1812).
fn native_name_known(name string) bool {
	dash := name.index('-') or { return false }
	if dash == 0 {
		return false
	}
	if name[..dash] in g_stdlib_builtin_by_family {
		return true
	}
	native_tables_build()
	return name in cx_native_names
}

fn native_tables_build() {
	if stdatomic.load_u64(&cx_native_families_built) == 0 {
		g_call_tables_mu.lock()
		if stdatomic.load_u64(&cx_native_families_built) == 0 {
			t_tables := start_trace_t()
			mut fams, mut names := native_families_from_sources()
			// a `cx build` executable carries the natives its program calls, as
			// the cx that built it knows them (cx-private#2049): its image embeds
			// no module source, so the bodies that call them are not here
			for n in g_payload_native_names {
				names[n] = true
				fams[n.all_before('-')] = true
			}
			cx_native_families, cx_native_names = fams.move(), names.move()
			start_trace_mark('native tables', '', t_tables)
			stdatomic.store_u64(&cx_native_families_built, 1)
		}
		g_call_tables_mu.unlock()
	}
}

// payload_natives_key is the key a `cx build` executable's modules section
// carries its program's natives under (native_names_called, one per line):
// no module key — a path or `bundled:<name>` — holds a NUL.
pub const payload_natives_key = '\x00native-names'

// payload_program_dir_key is the key a `cx build` executable's modules section
// carries its program file's directory under (cx-private#2049): OUT roots its
// carried modules there, so a refusal names a module by the path cx names it
// by; the texts are still read from the payload, never the disk.
pub const payload_program_dir_key = '\x00program-dir'

// g_payload_native_names is the natives a `cx build` executable's program
// calls (set_bundled_modules takes them out of its modules section); empty in
// every other process.
__global g_payload_native_names = []string{}

// native_names_called answers each native primitive `src` calls — a `$name`
// that native_name_known answers from the registered module bodies — once, in
// the order of first call. `cx build` carries them for OUT (cx-private#2049):
// OUT carries only the modules its program imports, so a native of a module
// it does not import (`[$str-upper $e]` with no [?lib] of strings) was no
// callable there, and given an err refused as no callable where cx answers
// the err.
pub fn native_names_called(src string) []string {
	native_tables_build()
	mut out := []string{}
	mut seen := map[string]bool{}
	mut i := 0
	for {
		at := src.index_after('\$', i) or { break }
		mut e := at + 1
		for e < src.len && ((src[e] >= `a` && src[e] <= `z`) || (src[e] >= `0` && src[e] <= `9`) || src[e] == `-`) {
			e++
		}
		name := src[at + 1..e]
		if name.contains('-') && name !in seen && name in cx_native_names {
			seen[name] = true
			out << name
		}
		i = if e > at + 1 { e } else { at + 1 }
	}
	return out
}

// native_families_from_sources answers the families and the whole native
// names the registered module bodies call.
fn native_families_from_sources() (map[string]bool, map[string]bool) {
	mut out := map[string]bool{}
	mut names := map[string]bool{}
	t := new_seeded_module_table()
	// A `[$fam-rest …]` call names a NATIVE only when no registered body
	// defines `fam-rest` itself: cx-platform-ux's ux.cx calls its own
	// `[?def no-placed-id …]`, which must not make every `no-…` name (the
	// letter's `[$no-such-verb …]`, gap-180) look resolvable.
	mut defs := map[string]bool{}
	for _, src in t.registered_sources {
		mut i := 0
		for {
			at := src.index_after('[?def ', i) or { break }
			mut j := at + 6
			for j < src.len && src[j] == ` ` {
				j++
			}
			k := j
			for j < src.len && ((src[j] >= `a` && src[j] <= `z`) || (src[j] >= `0` && src[j] <= `9`) || src[j] == `-`) {
				j++
			}
			if j > k {
				defs[src[k..j]] = true
			}
			i = j
		}
	}
	for _, src in t.registered_sources {
		mut i := 0
		for {
			at := src.index_after('[\$', i) or { break }
			mut j := at + 2
			for j < src.len && ((src[j] >= `a` && src[j] <= `z`) || (src[j] >= `0` && src[j] <= `9`)) {
				j++
			}
			if j < src.len && src[j] == `-` && j > at + 2 {
				mut e := j
				for e < src.len && ((src[e] >= `a` && src[e] <= `z`) || (src[e] >= `0` && src[e] <= `9`) || src[e] == `-`) {
					e++
				}
				if src[at + 2..e] !in defs {
					out[src[at + 2..j]] = true
					names[src[at + 2..e]] = true
				}
			}
			i = j
		}
	}
	return out, names
}

// err_param_receives reports whether argument `i` of a call to `cl` binds a
// `::err` typed parameter: the one parameter position that RECEIVES an err
// instead of propagating it (code.md §9.2 ERR-PROP-1 names "a `::err` typed
// parameter" among the named handlers; §12.7.1: `$e::err` binds a matched err
// whole "in a [case] arm, a [?for] typed bind and a `::err` parameter alike";
// cx-core-code#153). The argument-to-parameter map is build_param_call_env's:
// a labelled argument fills the named parameter of its label, the unlabelled
// ones fill the positional parameters in order, and a rest parameter takes
// every remaining positional argument as one sequence (no `::err` reading
// there). Only the cold err path calls this.
fn err_param_receives(cl &Closure, i int, labels []string) bool {
	if cl.param_specs.len == 0 || cl.builtin_name != '' || cl.operator_head() != ''
		|| cl.partial_target().len > 0 {
		return false
	}
	label := if i < labels.len { labels[i] } else { '' }
	if label != '' {
		for p in cl.param_specs {
			if p.is_named && p.name == label {
				return p.type_src.trim_space() == 'err'
			}
		}
		return false
	}
	mut pos := 0
	for j in 0 .. i {
		if j >= labels.len || labels[j] == '' {
			pos++
		}
	}
	mut k := 0
	for p in cl.param_specs {
		if p.is_named {
			continue
		}
		if p.is_rest {
			return false
		}
		if k == pos {
			return p.type_src.trim_space() == 'err'
		}
		k++
	}
	return false
}

// call_arg_binds_err_param is err_param_receives for eval_call, which has not
// resolved its head yet: the head resolves as eval_call_dispatch resolves it — a
// binding that holds a callable first, then a [?def] of the frame or the scope.
fn call_arg_binds_err_param(c cx.ProgramCall, i int, env MatchEnv) bool {
	pbv := env.bind_ptr(c.name)
	if pbv != unsafe { nil } {
		cl := resolve_closure(unsafe { *pbv }, env) or { return false }
		return err_param_receives(&cl, i, c.arg_labels())
	}
	cl := lookup_closure(c.name, env) or { return false }
	return err_param_receives(&cl, i, c.arg_labels())
}

// call_err_arg_answer is eval_call's §9.2 answer for a call whose argument `e`
// is an err: the err itself when the head resolves (or the call is in a
// bundled module body), else the unresolved-call tail's own answer.
fn call_err_arg_answer(c cx.ProgramCall, args []cx.Node, e cx.Node, mut env MatchEnv) !cx.Node {
	// an expression head's call (cx-core-code#199) resolves by its value
	if c.pos().foreign || c.name == cx.program_apply_name || call_name_resolves(c.name, mut env) {
		return e
	}
	if c.name.starts_with(builtin_escape_prefix) {
		return eval_builtin_escape(c, args, mut env)
	}
	return eval_call_undefined(c, args, mut env)
}

// ── `$builtin:NAME` — the qualified escape to a shadowed builtin (gap-183) ──
//
// A [?def div] rebinds `$div` for its whole program or module (§6.1: a user
// def shadows the builtin), and the builtin had no other spelling: `$cx:div`
// and `$core:div` are unknown, so a module that must DEFINE `div`, `abs` or
// `sum` (an exercise's API) could not also call the builtin of that name from
// the body — `[?def div ($p $q) [$div $p $q]]` is unbounded self-recursion.
// `builtin:` is the reserved prefix that always reaches the core builtin
// chain: no binding, no closure of the frame or the program scope and no
// module member is consulted, so nothing a program defines can capture it.
// A name the builtin chain does not answer refuses CXER0136, naming the
// escape, and a builtin given unusable arguments answers the #536 diagnostic
// as the plain call would.
const builtin_escape_prefix = 'builtin:'

fn eval_builtin_escape(c cx.ProgramCall, args []cx.Node, mut env MatchEnv) !cx.Node {
	name := c.name[builtin_escape_prefix.len..]
	if name == '' {
		return mk_err('cx-err:CXER0136', 'E_NO_CALLABLE: `\$builtin:` names no builtin — write [\$builtin:NAME …]')
	}
	bc := cx.program_call(cx.ProgramCallFields{
		...c.fields()
		name: name
	})
	if name in ['filter', 'map', 'reduce', 'meta-of', 'max-by', 'min-by'] {
		return eval_call_special_head(bc, args, mut env)
	}
	if r := eval_fp_builtin(name, args, mut env) {
		return r
	}
	if r := dispatch_call_fallback(name, args, mut env) {
		return r
	}
	if builtin_dispatchable(name) {
		return builtin_args_diagnostic(name, args)
	}
	return mk_err('cx-err:CXER0136', 'E_NO_CALLABLE: no builtin "${name}" — `\$builtin:NAME` reaches only a core builtin or a native primitive')
}

// source_native_families answers every family a source text names as a
// native: the `<fam>` of each `$<fam>-…` in it, a call head (`[$store-open …]`)
// or a value (`$store-open` passed to a function). `cx build` reads the
// program's closure with it to choose the platform packs OUT links
// (cx-private#2008); it reads the whole text, strings and comments too, so it
// can only name more families than are called, never fewer.
pub fn source_native_families(src string) map[string]bool {
	mut out := map[string]bool{}
	mut i := 0
	for {
		at := src.index_after('\$', i) or { break }
		mut j := at + 1
		for j < src.len && ((src[j] >= `a` && src[j] <= `z`) || (src[j] >= `0` && src[j] <= `9`)) {
			j++
		}
		if j < src.len && src[j] == `-` && j > at + 1 {
			out[src[at + 1..j]] = true
		} else if j > at + 1 && src[at + 1] >= `a` && src[at + 1] <= `z` {
			// a bare name (`$sort`, `$keys`) is a family of its own: a slot
			// whose dispatcher answers it declares it (stdlib_slots.v), so a
			// program that calls it links that slot (cx-private#2049). A
			// variable spelled like one links the slot too — an over-count,
			// never a missing callable. A name that is only a slot's family
			// (`$re`, `$log`, `$path` — a variable, never a native no
			// dispatcher answers bare) links nothing (cx-core-code#268).
			n := src[at + 1..j]
			if !bare_name_names_no_native(n) {
				out[n] = true
			}
		}
		i = if j > at { j } else { at + 1 }
	}
	return out
}

// source_directive_names answers the name of every `[?name` in a source text
// (cx-private#2008: a platform pack is linked when its program writes one of
// the pack's directives).
pub fn source_directive_names(src string) map[string]bool {
	mut out := map[string]bool{}
	mut i := 0
	for {
		at := src.index_after('[?', i) or { break }
		mut j := at + 2
		for j < src.len && ((src[j] >= `a` && src[j] <= `z`) || (src[j] >= `0` && src[j] <= `9`) || src[j] == `-`) {
			j++
		}
		if j > at + 2 {
			out[src[at + 2..j]] = true
		}
		i = j
	}
	return out
}
