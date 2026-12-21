module code

import cx
import os
import sync

// stdlib_codec.v — registry-driven in-program codec surface (design D2/D6).
//
// ONE dispatch covers EVERY codec in the cx registry: `<fmt>-parse`,
// `<fmt>-emit`, `<fmt>-parse-bytes`, `<fmt>-emit-bytes` route to the
// node-level entry points in `vcx/cx/codec.v` (codec_parse_node /
// codec_emit_node / codec_parse_bytes_node / codec_emit_bytes_node). Adding a
// codec to the registry makes it callable in-program with no edit here — the
// loop reads `cx.codec_names()`.
//
// Chained AFTER the dedicated stdlib codec modules (json/csv/url/html) in
// `stdlib_dispatch.v`, so those keep precedence on a name clash until S3 folds
// their implementations onto this same registry. In practice this dispatch
// serves the codecs that have NO dedicated module today — cx, xml, yaml, toml,
// md, and the binary codecs (cxcol/data-bin/ast, `*-bytes` only).
//
// Purity (§5): codecs are pure `bytes ⇄ tree` transforms. These primitives are
// unclassified → default-pure under purity_checker.v, charge no capability.

const codec_parse_err = 'cx-err:CXER0100' // PARSE_ERROR (conversions.md §)

// codec_err_value is the Ring-1 half of the CR-2 contract: the Ring-0 codec
// core speaks V `!` errors whose message carries the TF-9 shape
// (`cx-err:CODE CLASS: …`), and this boundary converts to an err VALUE
// EXACTLY ONCE — preserving the code the message already names instead of
// stamping `fallback` over it.
//
// It exists because #1147 gave the registry emit seam a refusal with a code
// of its own (`cx-err:CXER0291`, E_FN_NOT_SERIALIZABLE): the previous
// `mk_err(codec_parse_err, err.msg())` would have put PARSE_ERROR in the code
// slot of a value whose message says CXER0291 — the same code-drop shape
// #1120 fixed one frame further out. `fallback` stays for the refusals whose
// message carries no code.
fn codec_err_value(msg string, fallback string) cx.Node {
	if msg.starts_with('cx-err:') {
		return mk_err(msg.all_before(' '), msg)
	}
	return mk_err(fallback, msg)
}

fn codec_str_node(s string) cx.Node {
	return cx.mk_string(s)
}

fn codec_bytes_node(b []u8) cx.Node {
	return bytes_node(b)
}

fn codec_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	if n.is_text_node() {
		n_txt := n.text_node()
		return n_txt.value
	}
	// R-A8 (#955): the codec surface dispatches one primitive per registered
	// format (`xml-parse` / `xml:parse`), so the owning module is recovered
	// from the primitive name at the chain head, not fixed here.
	note_operand_fault('', '', 'string', n)
	return none
}

// codec_name_of extracts a codec name from a string OR atom scalar (a leading
// `:` is tolerated), or a TextNode.
fn codec_name_of(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value().trim_left(':')
		}
	}
	if n.is_text_node() {
		n_txt := n.text_node()
		return n_txt.value
	}
	return none
}

// codec_is_atom reports whether `n` is the atom `:name`.
fn codec_is_atom(n cx.Node, name string) bool {
	if n.is_scalar_node() && n.scalar_kind() == cx.ScalarType.atom_type {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value().trim_left(':') == name
		}
	}
	return false
}

// codec_convert implements `[$convert SRC :from <codec> :to <codec>]` (codec.md
// §7) — sugar over the one registry, equivalent to
// `[$<to>:emit [$<from>:parse SRC]]`. It scans for the `:from`/`:to` atom
// markers (codec names accepted as atom OR string), takes the first positional
// string as SRC, and routes through `convert_by_name`. NOT a parallel impl.
fn codec_convert(args []cx.Node) ?cx.Node {
	mut src := ''
	mut have_src := false
	mut from := ''
	mut to := ''
	mut i := 0
	for i < args.len {
		a := args[i]
		if codec_is_atom(a, 'from') && i + 1 < args.len {
			from = codec_name_of(args[i + 1]) or { '' }
			i += 2
			continue
		}
		if codec_is_atom(a, 'to') && i + 1 < args.len {
			to = codec_name_of(args[i + 1]) or { '' }
			i += 2
			continue
		}
		if !have_src {
			if s := codec_arg_str(a) {
				src = s
				have_src = true
			}
		}
		i++
	}
	if !have_src {
		return mk_err(codec_parse_err, 'E_CONVERT: [\$convert] needs a source string')
	}
	if from == '' || to == '' {
		return mk_err(codec_parse_err, 'E_CONVERT: [\$convert] needs :from and :to codec names')
	}
	out := cx.convert_by_name(src, from, to, false) or { return mk_err(codec_parse_err, err.msg()) }
	return codec_str_node(out)
}

fn codec_registry_dispatch(name string, args []cx.Node) ?cx.Node {
	if name == 'convert' {
		return codec_convert(args)
	}
	for fmt in cx.codec_names() {
		// every name this loop answers is `<fmt>-<op>` (or `cx:<op>`): a name
		// that does not start so is not this format's, and is skipped before
		// any of the per-format names below is built — they were built for
		// EVERY format on every call that reached this dispatcher, a dozen
		// string allocations a call (cx-private#1869: ~7 % of template-render)
		if name.len <= fmt.len || !name.starts_with(fmt)
			|| (name[fmt.len] != `-` && !(fmt == 'cx' && name[fmt.len] == `:`)) {
			continue
		}
		// cx-private#1789: an interchange emit of a value holding an [err]
		// at any depth answers that err (err_boundary.v).
		if args.len >= 1 && fmt !in err_carrier_codecs
			&& name in ['${fmt}-emit', '${fmt}-emit-with-opts', '${fmt}-emit-bytes'] {
			if e := propagate_err_at_emit(args[0]) {
				return e
			}
		}
		// FLAT `<fmt>-<op>` dispatch names ONLY (#1116, audit F17): the
		// namespaced `<fmt>:<op>` form resolves exclusively through a module
		// import (`[?lib 'cx-stdlib/<fmt>']` — synthesized or dedicated), so
		// module namespaces are CLOSED. Accepting `<fmt>:<op>` here let a verb
		// a module does not define (`csv:parse-bytes`) fall through to the
		// conversion-lane native with the opposite typing policy under the
		// module's own prefix — defeating codec.md §6 at the dispatch layer.
		// ONE exception, spec'd: the `cx:` module is Always-on
		// (modules/cx.md §1 — no [?lib] required), so its qualified names
		// keep dispatching here.
		colon_ok := fmt == 'cx'
		if name == '${fmt}-parse' || (colon_ok && name == '${fmt}:parse') {
			if args.len < 1 {
				return none
			}
			s := codec_arg_str(args[0]) or { return none }
			return codec_program_value(cx.codec_parse_node(fmt, s) or {
				return mk_err(codec_parse_err, err.msg())
			})
		}
		if name == '${fmt}-parse-bytes' || (colon_ok && name == '${fmt}:parse-bytes') {
			if args.len < 1 {
				return none
			}
			s := codec_arg_str(args[0]) or { return none }
			return codec_program_value(cx.codec_parse_bytes_node(fmt, s.bytes()) or {
				return mk_err(codec_parse_err, err.msg())
			})
		}
		// parse-many (cx-private#1872 §8): every document of a stream, as the
		// sequence of their values
		if (name == '${fmt}-parse-many' || name == '${fmt}-parse-many-bytes')
			&& cx.codec_is_multi_document(fmt) {
			if args.len < 1 {
				return none
			}
			s := codec_arg_str(args[0]) or { return none }
			docs := if name.ends_with('-bytes') {
				cx.codec_parse_bytes_nodes(fmt, s.bytes()) or {
					return mk_err(codec_parse_err, err.msg())
				}
			} else {
				cx.codec_parse_nodes(fmt, s) or { return mk_err(codec_parse_err, err.msg()) }
			}
			return cx.mk_element(cx.Element{
				name:  seq_marker_name
				items: docs.map(codec_program_value(it))
			})
		}
		if name == '${fmt}-emit' || (colon_ok && name == '${fmt}:emit') {
			if args.len < 1 {
				return none
			}
			// #918: lower the program-side collection markers to cx-native
			// nodes BEFORE the codec boundary — a raw sequence/array marker
			// element carries no kind for the codec to emit from.
			out := cx.codec_emit_node(fmt, flatten_node(args[0]), false) or {
				return codec_err_value(err.msg(), codec_parse_err)
			}
			return codec_str_node(out)
		}
		// The with-opts pair (codec.md §3.2, RULED: TF-3). Flat names only —
		// the same closed-namespace rule as the mandatory four (#1116). A
		// format with no options in a column never gets the [?def], so the
		// verb is an unknown-callable there rather than a silent no-op.
		if name == '${fmt}-parse-with-opts' {
			if args.len < 2 {
				return none
			}
			s := codec_arg_str(args[0]) or { return none }
			o := codec_build_opts(fmt, args[1], true) or {
				return mk_err(codec_parse_err, err.msg())
			}
			// cx-private#2008: in the link kit the policy parse is the xml
			// codec's hook (g_codec_parse_with_opts, set by codec_hook_xml),
			// which cx build fills for a closure that names the xml codec, as
			// it installs the codec itself; outside the kit the call is direct.
			// Only xml defines a parse option (codec.md §3.2), and a codec the
			// fill leaves out is not in codec_names(), so the arm is not reached
			// with the hook unset; if it were, it answers as an unknown codec.
			$if cx_kit ? {
				if isnil(g_codec_parse_with_opts) {
					return mk_err(codec_parse_err, 'unknown codec: ${fmt}')
				}
				return codec_program_value(g_codec_parse_with_opts(fmt, s, o) or {
					return mk_err(codec_parse_err, err.msg())
				})
			} $else {
				return codec_program_value(cx.codec_parse_node_with_opts(fmt, s, o) or {
					return mk_err(codec_parse_err, err.msg())
				})
			}
		}
		if name == '${fmt}-emit-with-opts' {
			if args.len < 2 {
				return none
			}
			o := codec_build_opts(fmt, args[1], false) or {
				return mk_err(codec_parse_err, err.msg())
			}
			// #918: same collection-marker lowering as the plain emit arm.
			out := cx.codec_emit_node_with_opts(fmt, flatten_node(args[0]), o) or {
				return codec_err_value(err.msg(), codec_parse_err)
			}
			return codec_str_node(out)
		}
		if name == '${fmt}-emit-bytes' || (colon_ok && name == '${fmt}:emit-bytes') {
			if args.len < 1 {
				return none
			}
			// #918: same lowering as the text arm.
			b := cx.codec_emit_bytes_node(fmt, flatten_node(args[0])) or {
				return codec_err_value(err.msg(), codec_parse_err)
			}
			return codec_bytes_node(b)
		}
	}
	return none
}

// ── init: NO codec registration happens here any more ────────────────────────
//
// RULED: CR-1 (#1126) — this init() used to be the seam through which three
// shipped codecs reached the one registry: json's strict parser, and html's and
// url's parse/emit halves (#1115). Every one of those cores is Ring-0 now
// (vcx/cx/parser_json_strict.v, vcx/cx/html_codec.v, vcx/cx/url_codec.v) and
// rides the BASE codec table, so the CLI (`--from=…`), the C ABI and
// convert_by_name reach them in EVERY artifact — not only in the ones that link
// `code`. An artifact without `code` (the shipped data profile's CLI,
// libcx-core) silently lacked all three while the ABI kept exporting their
// symbols; that class of divergence is what the move removes.
//
// `cx.register_codec` REMAINS as the runtime-extension seam (it is surface),
// but no shipped codec uses it. CR-3's registry-inventory record makes any
// future overlay use VISIBLE at the extraction gate instead of silent.
//
// What is left here is the http client pool and the ring registries.
// gc_start_mb: CX_GC_START_MB — the run starts with the collector's trigger
// floored this many MB above the live heap (default 2; 0 the arm before;
// https://github.com/cx-home/cx-private/issues/2119 G2). The collector's first trigger is 256 KB of headroom: a 2,000-row
// mandelbrot run took its first collection inside the [par] call with every
// worker stopped ('gc 0 at marked 0 MB', box-p p7a/b1.rc) and one more after —
// 2 of its 10.6 ms run; VGC_NEXT_GC_MB=16 run-wide read 10.29 vs 10.69 ms with
// no collection and a lower peak (9.65 vs 9.9 MB, d2119/split1.rc). The floor
// is the START trigger only (V's gc_hold_trigger_mb, never given back): the
// first collection sets its own trigger and the pacing is as before from
// there; a trigger already higher (VGC_NEXT_GC_MB) is left. Called at the top
// of main (vcx/cmd/main.v), not from a module's init(): the collector sets its
// start trigger (vgc_init) after every init() has run, so a hold made there
// was overwritten — box-p g2b.log: '[par] collector held: trigger 256 -> 49152
// KB' and 2 collections with the floor on and off alike.
//
// G2' (RULING design-private2119g 18:14 ET 12-05): 2 MB, not the 4 it was
// first built with (Go's minimum heap goal). The floor stays until the first
// collection, so a program of many [par] calls carried it over every call —
// 8 calls of 256 mandelbrot rows at 2,000, each call's rows written and dead
// at once, peaked 12.9-13.1 MB at 4 against 10.4-10.9 on the build before the
// floor; at 2 it reads 10.6-10.7 (box-p g2q.log; box-2, 28 workers: 10.7 at 2,
// 12.4 at 4, 10.8 with no floor). The 2,000-row run the floor is for
// allocates between 1 and 2 MB the collector sees: no collection at 2, 3 or
// 4, 1 at 1, 2 at 0 on both boxes, and its peak is the lowest at 2. Ending
// the floor at the first [par] call's release instead was built and read
// (pp2119-p6d/g2p2 899c8ce2f): that run was back at 2 collections.
pub fn gc_start_floor() {
	v := os.getenv('CX_GC_START_MB')
	mb := if v == '' || v.int() < 0 { 2 } else { v.int() }
	if mb > 0 {
		_ = gc_hold_trigger_mb(mb)
	}
}

fn init() {
	// cx-core-code#142: the purity checker's two directive tables are shared
	// read-only and built on their first read (purity_checker.v), not here:
	// cx-private#2068.
	// cx-core-code#138: the process-global handle registries (handle_registry.v), live before
	// any thread exists — `[par k]` workers open, look up and close handles concurrently.
	ft_reg_init()
	bus_reg_init()
	watch_reg_init()
	$if !cx_no_pack_io ? {
		io_reg_init()
	}
	$if !cx_no_pack_process ? {
		proc_reg_init()
	}
	$if !cx_no_pack_http_client ? {
		net_reg_init()
	}
	// cx-private#1820 §5: the long-string index table (stdlib_strings.v).
	str_idx_init()
	// cx-private#1869 / #1910: the json emit buffer pool (stdlib_json.v).
	json_emit_buf_init()
	// #234: init the client connection pool (stdlib_http.v) — init runs
	// once before any thread, so the pool is race-free to lock thereafter.
	// RING 1 (seam H): the pool belongs to the http-client pack, so it
	// stayed here at the module split. Compiled out with the pack (I4).
	$if !cx_no_pack_http_client ? {
		g_http_pool_mu = sync.new_mutex()
		g_http_pool.clear() // _vinit made it live (cx-private#2068: no second make)
	}
	// I3 Ring-1/2 dispatch seam: make the registry containers live
	// (ring_registry.v). The Ring-2 pack REGISTRATION — plus the
	// the store discovery globals seeds and services_listener_init_globals that used to
	// sit here (seam G) — lives in the platform module's own init()
	// (vcx/platform/platform_init.v), which V runs after this one because
	// platform imports code. An artifact that never imports platform gets
	// live-but-empty registries: every ring-2 name falls through to the
	// not-in-subset refusal (the §4 profile behavior).
	ring_registry_init()
	// cx-private#2008 slice 2.2: in the link kit code's dispatchers sit in
	// the slot table, which the fill installs (stdlib_slots.v)
	$if cx_kit ? {
		code_slots_init()
	}
	// cx-private#1812 gap-183: Ring-0 lint (CX-L012, a [?def] shadowing a
	// builtin) reads the §6.5.x builtin set — the table cx:builtins
	// publishes — through this registration, as the rings' registries do.
	// cx-core-data#54: a PREDICATE, asked per [?def] name, so no process pays
	// for the builtin name list at start-up — and (cx-core-code#63) the purity
	// table behind it is built on that first ask, not at init.
	g_bpr_mu = sync.new_mutex()
	g_purity_asked_mu = sync.new_mutex()
	g_codec_src_mu = sync.new_mutex()
	g_xlsx_fixed_mu = sync.new_mutex()
	cx.register_lint_builtin_pred(lint_is_builtin_name)
	// cx-private#1821 §13 (gap-289): CX-L013 (a [?def] body reading a variable
	// nothing binds) asks the evaluator's own function-value rule — the D1
	// fallback eval_binding_opt applies to a bare `$floor` — before it reports
	// a name, so a builtin passed as a value is never flagged.
	cx.register_lint_fn_value_names(builtin_fn_name)
	// cx-core-code#195: CX-L020 (a pure [?def] whose body calls an impure
	// builtin or def) asks the static purity check the def's registration
	// runs (eval.v: CXER0233), over the def and its sibling defs.
	cx.register_lint_def_purity(lint_def_purity_reason)
	// D71a: the builtin-dispatch registry a product's own init() fills
	// (stdlib_builtin_registry.v) — live before any product's init() runs,
	// and filled by none of this module's code: sasl, smtp and imap are
	// cx-platform-mail's, installed by mail's init().
	stdlib_builtin_registry_init()
	product_source_registry_init()
	// D73a: the CLI verb registry, the same turn one level up — a product's
	// init() registers its verbs, cmd's table reads them (cli_verb_registry.v).
	cli_verb_registry_init()
	// RS-13: the authority-basis serialization mutex (#997). A reference
	// rwmutex, allocated before any thread exists — it was platform_init.v's
	// until the decision half came down into Ring 1.
	authz_init_globals()
	// RS-5 (#1591 item 7): the Ring-1 packs that came down from platform by
	// the membership test — bus, the xsp frame codec, io's watch handle —
	// register their env-aware arms, subscription ops and purity rows here,
	// before platform's init() adds its own (ring1_register.v says why the
	// registry and not a chain slot).
	ring1_register_all()
	// cx-private#1581: what code itself registered, so the module loader can
	// tell a platform product's registrations (made by its own init(), after
	// this one) from Ring 1's own (platform_code_present).
	g_ring1_registry_size = ring_registry_size()
	// cx-private#1552: the lifecycle-hook registry `cx test` reads. The generated
	// _vinit has made the __global map live; a second make here was start-up
	// allocation every process paid (cx-private#2068).
	g_test_hooks.clear()
	// #1515 (RULED: GRADER-1): the module loader's shared Pass-1 parse cache.
	// Here for the same reason as the pool above — `init()` runs once before
	// any thread, so the map and its mutex are live and race-free thereafter,
	// and a zeroed value-typed mutex is not a usable pthread mutex on Darwin.
	module_parse_cache_init()
	tzif_cache_init()
	// cx-core-code#389: the CXPath cache of select_path_* (select.v)
	select_path_cache_init()
}

// json_codec_parse and codec_node_err are GONE (RULED: CR-1/CR-2, #1126); so
// are html_codec_parse/emit and url_codec_parse/emit, plus url's own
// value→`!` lifter (url_err_text).
//
// Every registry adapter is Ring-0 now (vcx/cx/parser_json_strict.v,
// html_codec.v, url_codec.v), and with them the value→`!` conversions
// codec_node_err and url_err_text performed. Those were the SECOND error
// conversion at one boundary: json's and url's cores built an err VALUE that
// the registry adapter unpacked back into a `!`, while xml/yaml/toml raise `!`
// and get converted the other way at the dispatch arms above. Two directions at
// one boundary is how json alone dropped its `cx-err:` code one frame from the
// surface (#1120) — and url, measured after the fact, dropped it the same way.
// Cores speak `!`; mk_err runs exactly once, here in Ring 1, where the §9.6
// raise-observe hook correctly fires.

// ── with-opts option reading (codec.md §3.2 — RULED: TF-3) ───────────────────

// codec_opts_map collects an opts map value into a key→node map, mirroring
// json_opts (the dedicated json module's reader) so the two option surfaces
// read a CX map the same way.
fn codec_opts_map(n cx.Node) map[string]cx.Node {
	mut m := map[string]cx.Node{}
	for e in n.map_entries() {
		if !e.is_decl() {
			m[e.key_str()] = e.value
		}
	}
	return m
}

// codec_opt_word reads an option value spelled as a string OR an atom
// (`whitespace: :preserve` and `whitespace: 'preserve'` are the same option),
// lower-cased with any leading `:` dropped.
fn codec_opt_word(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value().trim_left(':').to_lower()
		}
	}
	if n.is_text_node() {
		n_txt := n.text_node()
		return n_txt.value.trim_left(':').to_lower()
	}
	return none
}

fn codec_opt_bool(n cx.Node) ?bool {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_bool() {
			return v.bool_value()
		}
	}
	return none
}

// codec_build_opts validates an opts map against the format's CLOSED key set
// and builds the CodecOpts. An unknown key is REFUSED naming what the format
// does accept: a silently-ignored option is a promise the caller believes and
// the codec did not keep.
fn codec_build_opts(fmt string, node cx.Node, is_parse bool) !cx.CodecOpts {
	allowed := if is_parse { cx.codec_parse_opt_keys(fmt) } else { cx.codec_emit_opt_keys(fmt) }
	verb := if is_parse { 'parse-with-opts' } else { 'emit-with-opts' }
	// The closure runs over EVERY entry — a declaration-only `{k: ::T}` one
	// included, which codec_opts_map drops — before any value is read, so a
	// declared key the codec does not define is as refused as a valued one
	// (README §4.1, cx-private#1812; RULED: GAPS-1). Only a `{…}` map is
	// checked here: a non-map argument keeps its existing behaviour.
	if node.is_map_node() {
		if k := opts_unknown_key(node, allowed) {
			return error('E_OPERAND_KIND: ${fmt}:${verb} does not accept the option `${k}` — ${fmt} accepts ${codec_opt_list(allowed)} (codec.md §3.2)')
		}
	}
	m := codec_opts_map(node)
	mut o := cx.CodecOpts{}
	for k, v in m {
		if k !in allowed {
			return error('E_OPERAND_KIND: ${fmt}:${verb} does not accept the option `${k}` — ${fmt} accepts ${codec_opt_list(allowed)} (codec.md §3.2)')
		}
		match k {
			'lossless' {
				o.lossless = codec_opt_bool(v) or {
					return error('E_OPERAND_KIND: ${fmt}:${verb} option `lossless` takes true or false')
				}
			}
			'whitespace' {
				w := codec_opt_word(v) or {
					return error('E_OPERAND_KIND: ${fmt}:${verb} option `whitespace` takes :default or :preserve')
				}
				if w !in ['default', 'preserve'] {
					return error('E_OPERAND_KIND: ${fmt}:${verb} option `whitespace` takes :default or :preserve, got :${w}')
				}
				o.whitespace = w
			}
			'entities' {
				e := codec_opt_word(v) or {
					return error('E_OPERAND_KIND: ${fmt}:${verb} option `entities` takes :preserve or :refuse')
				}
				if e !in ['preserve', 'refuse'] {
					return error('E_OPERAND_KIND: ${fmt}:${verb} option `entities` takes :preserve or :refuse, got :${e}')
				}
				o.entities = e
			}
			else {}
		}
	}
	return o
}

fn codec_opt_list(keys []string) string {
	if keys.len == 0 {
		return 'no options'
	}
	return keys.map('`${it}`').join(', ')
}

// lint_is_builtin_name is CX-L012's builtin test (cx-core-data#54): a name the
// §6.5.x builtin set — the table cx:builtins publishes — carries, directives
// (the `?`-led rows) excluded.
fn lint_is_builtin_name(n string) bool {
	return !n.starts_with('?') && builtin_purity_has(n)
}

// codec_program_value lifts a codec's parse result onto the program's value
// model (cx-private#1872 §1): the codecs build cx-native ArrayNode /
// SequenceNode collections, while every program value — what [$json:parse]
// answers, what a `[a, b]` literal evaluates to — carries an array or a
// sequence as its `__cx_arr__` / `__cx_seq__` marker. A native collection
// handed to the program printed and walked like one but was a different kind
// to the rest: [$count] answered 1 for a sequence of two, [$json:emit] refused
// it (CXER3103), and it was not equal to the same array from [$json:parse]
// (`[$yaml:parse '- a\n- b\n']`, `[$cx:parse "['a', 'b']"]`). The walk
// rebuilds only what it changes; a subtree with no native collection is
// returned by identity. The emit side lowers markers again (flatten_node, #918).
pub fn codec_program_value(n cx.Node) cx.Node {
	v, _ := codec_lift_walk(n)
	return v
}

fn codec_lift_walk(n cx.Node) (cx.Node, bool) {
	if n.is_array_node() {
		mut items := []cx.Node{}
		for it in n.array_items() {
			v, _ := codec_lift_walk(it)
			items << v
		}
		return mk_arr_value(items), true // cx-examples#249
	}
	if n.is_sequence_node() {
		mut items := []cx.Node{}
		for it in n.sequence_node().items {
			v, _ := codec_lift_walk(it)
			items << v
		}
		return cx.mk_element(cx.Element{ name: seq_marker_name, items: items }), true
	}
	if n.is_map_node() {
		m := n.map_node()
		mut changed := false
		mut entries := []cx.MapEntry{}
		for i, e in m.entries() {
			v, sub := codec_lift_walk(e.value)
			if sub && !changed {
				entries = m.entries()[..i].clone()
				changed = true
			}
			if changed {
				entries << cx.MapEntry{
					...e
					value: v
				}
			}
		}
		if !changed {
			return n, false
		}
		return cx.mk_map_node(cx.MapNode{
			...*m
			es: entries
		}), true
	}
	// a shaped record list (columnar.md §4.1) whose columns are all scalar holds no native
	// collection — each record is a map of scalars — so it is answered by identity without
	// reading it into records (element() would build its records-as-maps twin; cx-core-data#83
	// row 5: a 1e6-row table read from the store)
	if l := n.shaped_record_list() {
		if codec_scalar_columns(l) {
			return n, false
		}
	}
	if n.is_element() {
		el := n.element()
		mut changed := false
		mut items := []cx.Node{}
		for i, it in el.items {
			v, sub := codec_lift_walk(it)
			if sub && !changed {
				items = el.items[..i].clone()
				changed = true
			}
			if changed {
				items << v
			}
		}
		if !changed {
			return n, false
		}
		return cx.mk_element(cx.Element{
			...*el
			items: items
		}), true
	}
	if n.is_document_node() {
		d := n.document_node()
		mut changed := false
		mut els := []cx.Node{}
		for i, it in d.elements {
			v, sub := codec_lift_walk(it)
			if sub && !changed {
				els = d.elements[..i].clone()
				changed = true
			}
			if changed {
				els << v
			}
		}
		if !changed {
			return n, false
		}
		return cx.mk_document_node(cx.DocumentNode{
			...*d
			elements: els
		}), true
	}
	return n, false
}

// codec_scalar_columns reports whether every chunk of `l` holds records in columns of scalar kinds
// only — no item chunk of whole values and no list, struct, union or node column.
fn codec_scalar_columns(l &cx.ShapedRecordList) bool {
	for ch in l.chunks {
		if !ch.is_records() {
			return false
		}
		for j in 0 .. ch.col_count() {
			match ch.col(j).kind() {
				.null_col, .integer, .float64, .boolean, .utf8, .dict, .decimal128 {}
				else {
					return false
				}
			}
		}
	}
	return true
}
