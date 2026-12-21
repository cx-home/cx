@[has_globals]
module code

import cx

// stdlib_slots.v — code's own dispatchers behind a slot table in the link kit
// (cx-private#2008 slice 2.2).
//
// An executable `cx build` makes holds only its program's import closure. The
// platform's packs already link only when the closure needs them (the
// composer's lines and cx_closure_fill, ring_registry.v). code's own
// dispatchers were the next hold: stdlib_builtin_chain calls each of them by
// name, so the linker kept every one in every executable. In the kit (-d
// cx_kit) the chain is this table instead: each dispatcher sits in a slot, an
// exported installer (`cx_code_slot_<name>`) puts it there, and code's init()
// calls cx_code_fill, whose weak default below installs every slot. The fill
// `cx build` writes for OUT is strong over it and calls only the installers of
// the slots whose families the closure names (code_slot_symbols_needed), so
// `-dead_strip` drops every other dispatcher. Outside the kit nothing here is
// called: the chain calls the dispatchers directly (stdlib_builtin_chain_every).
//
// The table is in the chain's order, the order stdlib_builtin_chain_every
// calls the dispatchers in: a name two dispatchers answer (`time-` has two)
// is answered by the first, as it always was. A slot's families are the
// segments before the first `-` of the names its dispatcher answers. They are
// declared here, and test_code_slots_answer_only_their_families holds each
// dispatcher to its declaration; the test also holds this order to the
// chain's. An `always` slot is installed in every executable: the products'
// families (registered_stdlib_builtin, cx-private#2008 slice 2.1 decides
// which products link), the platform packs (ring2_stdlib_builtin), the time
// arity refusal and the codec registry, which answers `convert` and `cx:` names.
//
// code.md §9.2: a native is a name a module body calls or a name of a
// registered family. In OUT a slot that is not linked answers nothing, so a
// name of its family refuses CXER0136 as a name of an unlinked product does;
// the closure scan (source_native_families) reads every `$fam-` in the
// closure's text, and every bare `$name`, so it links every slot a source can
// call: a slot whose dispatcher answers a bare name (`similar`'s `sort`,
// `csv`'s `keys`) declares that name as a family (cx-private#2049).

struct CodeSlot {
	name     string
	families []string
	always   bool
}

const code_slots = [
	CodeSlot{'math', ['math'], false},
	CodeSlot{'strings', ['str'], false},
	CodeSlot{'bytes', ['bytes'], false},
	CodeSlot{'zip', ['zip'], false},
	CodeSlot{'xlsx', ['xlsx', 'ods'], false},
	CodeSlot{'oidc', ['oidc'], false},
	CodeSlot{'tar', ['tar'], false},
	CodeSlot{'scim', ['scim'], false},
	CodeSlot{'saml', ['saml'], false},
	CodeSlot{'sasl', ['sasl'], false},
	CodeSlot{'set', ['set'], false},
	CodeSlot{'heap', ['heap'], false},
	CodeSlot{'pdf', ['pdf'], false},
	CodeSlot{'image', ['image'], false},
	CodeSlot{'pdf-write', ['pdf'], false},
	CodeSlot{'registered', [], true},
	CodeSlot{'email', ['email'], false},
	CodeSlot{'path', ['path'], false},
	CodeSlot{'hash', ['hash'], false},
	CodeSlot{'diagram', ['diagram'], false},
	CodeSlot{'env', ['env'], false},
	CodeSlot{'random', ['random'], false},
	CodeSlot{'uuid', ['uuid'], false},
	CodeSlot{'format', ['format'], false},
	CodeSlot{'time-arity', [], true},
	CodeSlot{'time-pure', ['time'], false},
	CodeSlot{'time-clock', ['time'], false},
	CodeSlot{'ring2', [], true},
	CodeSlot{'http-client', ['http'], false},
	CodeSlot{'json', ['json'], false},
	CodeSlot{'re', ['re'], false},
	CodeSlot{'csv', ['csv', 'keys'], false},
	CodeSlot{'url', ['url'], false},
	CodeSlot{'crypto', ['crypto'], false},
	CodeSlot{'openpgp', ['openpgp'], false},
	CodeSlot{'geo', ['geo'], false},
	CodeSlot{'graph', ['graph'], false},
	CodeSlot{'mime', ['mime'], false},
	CodeSlot{'validate', ['validate'], false},
	CodeSlot{'html', ['html'], false},
	CodeSlot{'i18n', ['i18n'], false},
	CodeSlot{'locale', ['locale'], false},
	CodeSlot{'ft', ['ft'], false},
	CodeSlot{'similar', ['similar', 'contains', 'distinct', 'group', 'join', 'sort', 'validate'], false},
	CodeSlot{'log', ['log'], false},
	CodeSlot{'test', ['test'], false},
	CodeSlot{'io', ['io'], false},
	CodeSlot{'prof', ['prof', 'perf'], false},
	CodeSlot{'process', ['process'], false},
	CodeSlot{'ffi', ['ffi'], false},
	CodeSlot{'sched', ['sched'], false},
	CodeSlot{'term', ['term'], false},
	CodeSlot{'jsonschema', ['jsonschema'], false},
	CodeSlot{'graphql', ['graphql'], false},
	CodeSlot{'soap', ['soap'], false},
	CodeSlot{'ws', ['ws'], false},
	CodeSlot{'codec', [], true},
]

// code_slot_bare_names are the names with no `-` that a slot's dispatcher
// answers (`similar`'s `sort`, `csv`'s `keys`); each is also declared among
// its slot's families. test_a_bare_name_links_only_the_slots_that_answer_it
// (build_slot_names_test.v) holds every dispatcher to this list.
const code_slot_bare_names = ['contains', 'distinct', 'join', 'sort', 'validate', 'keys']

// bare_name_names_no_native answers whether a bare `$name` names no native: a
// family of a slot or a Ring-1 pack (the segment before the `-` of the names
// they answer: `iowatch` answers `io-watch`, never a bare `io`) that no
// dispatcher answers without a `-` and no Ring-2 pack claims (a product's
// families stay counted as written). The closure scan (source_native_families) links nothing
// for it: it is a variable or a parameter spelled like a family — cx-stdlib/
// math's `($re::any $im::any)` linked the re slot, and RE2 with it, into every
// executable importing math (cx-core-code#268).
pub fn bare_name_names_no_native(n string) bool {
	if n in code_slot_bare_names {
		return false
	}
	if !code_slots.any(n in it.families) && !ring1_packs.any(n in it.families) {
		return false
	}
	for _, fs in g_ring2_pack_families {
		if n in fs {
			return false
		}
	}
	return true
}

__global (
	g_code_slot_fns []StdlibBuiltin
	g_code_slot_on  []bool
	g_code_slot_io  int
	g_code_slot_json int
	// the strings and set slots, which forward_native_call asks directly in
	// the kit (cx-private#2008)
	g_code_slot_strings int
	g_code_slot_set     int
	// the time-pure slot, which the sched pack's timers ask directly in the
	// kit (sch_time; cx-private#2008)
	g_code_slot_time_pure int
	// the time-clock slot, which a clock forwarder asks directly in the kit
	// (forward_time_call, cx-core-code#471)
	g_code_slot_time_clock int
)

// code_slot_symbol is the exported installer of a slot.
fn code_slot_symbol(name string) string {
	return 'cx_code_slot_' + name.replace('-', '_')
}

// code_slot_symbols_needed answers, in chain order, the installers of the
// slots a program needs: those with a family among `families` (the natives
// its closure names). An always slot is installed by code's init() itself.
pub fn code_slot_symbols_needed(families map[string]bool) []string {
	return code_slots_needed(families).map(code_slot_symbol(it))
}

// fill_every_families answers every native family a slot, a Ring-1 pack or a
// Ring-2 pack claims, and every directive a Ring-2 pack claims: the closure
// of a program that resolves a module at run time (an https or pkg: [?lib])
// is not known when cx build fills OUT, so OUT is filled with all of them,
// as the kit's own weak fills are (cx-private#2008).
pub fn fill_every_families() (map[string]bool, map[string]bool) {
	mut fams := map[string]bool{}
	mut dirs := map[string]bool{}
	for s in code_slots {
		for f in s.families {
			fams[f] = true
		}
	}
	for p in ring1_packs {
		for f in p.families {
			fams[f] = true
		}
	}
	for _, fs in g_ring2_pack_families {
		for f in fs {
			fams[f] = true
		}
	}
	for _, ds in g_ring2_pack_directives {
		for d in ds {
			dirs[d] = true
		}
	}
	return fams, dirs
}

// code_slots_needed answers the names of those slots (OUT's record names them).
pub fn code_slots_needed(families map[string]bool) []string {
	mut out := []string{}
	for s in code_slots {
		if !s.always && s.families.any(it in families) {
			out << s.name
		}
	}
	return out
}

fn code_slot_index(name string) int {
	for i, s in code_slots {
		if s.name == name {
			return i
		}
	}
	panic('code_slot_index: no slot ${name}')
}

fn code_slot_none(name string, args []cx.Node) ?cx.Node {
	return none
}

fn code_slot_install(name string, f StdlibBuiltin) {
	i := code_slot_index(name)
	g_code_slot_fns[i] = f
	g_code_slot_on[i] = true
}

// code_slots_init makes the table live with every slot empty, installs the
// always slots, then runs the fill (the kit's weak one installs every slot).
// code's init() calls it in the kit only.
fn code_slots_init() {
	g_code_slot_fns = []StdlibBuiltin{len: code_slots.len, init: code_slot_none}
	g_code_slot_on = []bool{len: code_slots.len}
	g_code_slot_io = code_slot_index('io')
	g_code_slot_json = code_slot_index('json')
	g_code_slot_strings = code_slot_index('strings')
	g_code_slot_set = code_slot_index('set')
	g_code_slot_time_pure = code_slot_index('time-pure')
	g_code_slot_time_clock = code_slot_index('time-clock')
	code_slot_install('registered', registered_stdlib_builtin)
	code_slot_install('time-arity', time_arity_slot)
	code_slot_install('ring2', ring2_stdlib_builtin)
	code_slot_install('codec', codec_registry_dispatch)
	C.cx_code_fill()
}

fn C.cx_code_fill()

// time_arity_slot is the chain's time- arity refusal (cx-core-code#180) as a
// slot: a short call is refused before either time arm indexes its arguments.
fn time_arity_slot(name string, args []cx.Node) ?cx.Node {
	if name.starts_with('time-') {
		if e := time_arity_refusal(name, args) {
			return e
		}
	}
	return none
}

// stdlib_builtin_chain_kit is the kit's chain: the table in order. The io-,
// sql- and json- names are asked of their own dispatcher first, as in
// stdlib_builtin_chain_every (cx-private#1886, cx-examples#301, #1869).
fn stdlib_builtin_chain_kit(name string, args []cx.Node) ?cx.Node {
	if name.starts_with('io-') && g_code_slot_on[g_code_slot_io] {
		if r := g_code_slot_fns[g_code_slot_io](name, args) {
			return r
		}
	}
	if name.starts_with('sql-') {
		if r := ring2_stdlib_builtin(name, args) {
			return r
		}
	}
	if name.starts_with('json-') && g_code_slot_on[g_code_slot_json] {
		if r := g_code_slot_fns[g_code_slot_json](name, args) {
			return r
		}
	}
	for i, f in g_code_slot_fns {
		if g_code_slot_on[i] {
			if r := f(name, args) {
				return r
			}
		}
	}
	return none
}

// code_fill_every is the kit's own fill: every slot, as the CLI has. OUT's
// fill, which `cx build` writes, is strong over it.
@[export: 'cx_code_fill']
@[weak]
fn code_fill_every() {
	code_slot_math()
	code_slot_strings()
	code_slot_bytes()
	code_slot_zip()
	code_slot_xlsx()
	code_slot_oidc()
	code_slot_tar()
	code_slot_scim()
	code_slot_saml()
	code_slot_sasl()
	code_slot_set()
	code_slot_heap()
	code_slot_pdf()
	code_slot_image()
	code_slot_pdf_write()
	code_slot_email()
	code_slot_path()
	code_slot_hash()
	code_slot_diagram()
	code_slot_env()
	code_slot_random()
	code_slot_uuid()
	code_slot_format()
	code_slot_time_pure()
	code_slot_time_clock()
	code_slot_http_client()
	code_slot_json()
	code_slot_re()
	code_slot_csv()
	code_slot_url()
	code_slot_crypto()
	code_slot_openpgp()
	code_slot_geo()
	code_slot_graph()
	code_slot_mime()
	code_slot_validate()
	code_slot_html()
	code_slot_i18n()
	code_slot_locale()
	code_slot_ft()
	code_slot_similar()
	code_slot_log()
	code_slot_test()
	code_slot_io()
	code_slot_prof()
	code_slot_process()
	code_slot_ffi()
	code_slot_sched()
	code_slot_term()
	code_slot_jsonschema()
	code_slot_graphql()
	code_slot_soap()
	code_slot_ws()
	codec_hook_xml()
	codec_hook_validator()
	// the native tier's generator (native_gen_hook_symbols)
	native_gen_install()
	// the fused for-comprehension passes (for_fused_hook_symbols)
	for_fused_install()
	// the concurrency, resilience and test directives (dir_ext_hook_symbols)
	dir_ext_install()
	// the program parser and lexer (program_parse_hook_symbols)
	program_parse_install()
}

// ── the installers, one a slot (a pack compiled out installs nothing) ──────

@[export: 'cx_code_slot_math']
fn code_slot_math() {
	code_slot_install('math', math_stdlib_builtin)
}

@[export: 'cx_code_slot_strings']
fn code_slot_strings() {
	code_slot_install('strings', strings_stdlib_builtin)
}

@[export: 'cx_code_slot_bytes']
fn code_slot_bytes() {
	code_slot_install('bytes', bytes_stdlib_builtin)
}

@[export: 'cx_code_slot_zip']
fn code_slot_zip() {
	code_slot_install('zip', zip_stdlib_builtin)
}

@[export: 'cx_code_slot_xlsx']
fn code_slot_xlsx() {
	code_slot_install('xlsx', xlsx_stdlib_builtin)
	// xlsx:rows' pull hook: host_pull_next calls it directly outside the kit;
	// in it, through this pointer, so the reader (and every byte source its
	// XlsxByteSource interface names, the http client's among them) links
	// only with this slot (cx-private#2008)
	$if cx_kit ? {
		g_host_pull_xlsx = xlsx_rows_pull
	}
}

@[export: 'cx_code_slot_oidc']
fn code_slot_oidc() {
	code_slot_install('oidc', oidc_stdlib_builtin)
}

@[export: 'cx_code_slot_tar']
fn code_slot_tar() {
	code_slot_install('tar', tar_stdlib_builtin)
}

@[export: 'cx_code_slot_scim']
fn code_slot_scim() {
	code_slot_install('scim', scim_stdlib_builtin)
}

@[export: 'cx_code_slot_saml']
fn code_slot_saml() {
	code_slot_install('saml', saml_stdlib_builtin)
}

@[export: 'cx_code_slot_sasl']
fn code_slot_sasl() {
	code_slot_install('sasl', sasl_stdlib_builtin)
}

@[export: 'cx_code_slot_set']
fn code_slot_set() {
	code_slot_install('set', set_stdlib_builtin)
}

@[export: 'cx_code_slot_heap']
fn code_slot_heap() {
	code_slot_install('heap', heap_stdlib_builtin)
}

@[export: 'cx_code_slot_pdf']
fn code_slot_pdf() {
	code_slot_install('pdf', pdf_stdlib_builtin)
}

@[export: 'cx_code_slot_image']
fn code_slot_image() {
	code_slot_install('image', image_stdlib_builtin)
}

@[export: 'cx_code_slot_pdf_write']
fn code_slot_pdf_write() {
	code_slot_install('pdf-write', pdf_write_builtin)
}

@[export: 'cx_code_slot_email']
fn code_slot_email() {
	code_slot_install('email', email_stdlib_builtin)
}

@[export: 'cx_code_slot_path']
fn code_slot_path() {
	code_slot_install('path', path_stdlib_builtin)
}

@[export: 'cx_code_slot_hash']
fn code_slot_hash() {
	code_slot_install('hash', hash_stdlib_builtin)
}

@[export: 'cx_code_slot_diagram']
fn code_slot_diagram() {
	code_slot_install('diagram', diagram_stdlib_builtin)
}

@[export: 'cx_code_slot_env']
fn code_slot_env() {
	$if !cx_no_pack_env ? {
		code_slot_install('env', env_stdlib_builtin)
	}
}

@[export: 'cx_code_slot_random']
fn code_slot_random() {
	$if !cx_no_pack_random ? {
		code_slot_install('random', random_stdlib_builtin)
	}
}

@[export: 'cx_code_slot_uuid']
fn code_slot_uuid() {
	code_slot_install('uuid', uuid_stdlib_builtin)
}

@[export: 'cx_code_slot_format']
fn code_slot_format() {
	code_slot_install('format', format_stdlib_builtin)
}

@[export: 'cx_code_slot_time_pure']
fn code_slot_time_pure() {
	code_slot_install('time-pure', time_pure_stdlib_builtin)
}

@[export: 'cx_code_slot_time_clock']
fn code_slot_time_clock() {
	$if !cx_no_pack_time ? {
		code_slot_install('time-clock', time_clock_stdlib_builtin)
	}
}

// HttpReceiveHook answers [?receive] over an http-client handle (an SSE
// source or a WebSocket connection), none for any other value.
type HttpReceiveHook = fn (from cx.Node, max int, deadline i64) ?cx.Node

// g_http_receive is that read in the link kit (eval_receive), set by the
// http-client slot's installer; nil when the slot is not linked
// (cx-private#2008).
__global g_http_receive = HttpReceiveHook(unsafe { nil })

@[export: 'cx_code_slot_http_client']
fn code_slot_http_client() {
	$if !cx_no_pack_http_client ? {
		code_slot_install('http-client', http_client_stdlib_builtin)
		// the SSE and websocket frame walks: direct calls in eval.v's [?for]
		// outside the kit; in it, through the walk registry, so they and the
		// client and TLS they reach link only with this slot (cx-private#2008)
		$if cx_kit ? {
			ring2_iter_walk_register(.iter_sse_events, iter_sse_events_walk, iter_sse_events_walk_streamed)
			ring2_iter_walk_register(.iter_ws_messages, iter_ws_messages_walk, iter_ws_messages_walk_streamed)
			// and the live https module transport (module_fetch_transport)
			g_module_fetch_https = module_fetch_https_live
			// and [?receive] over an SSE source or a WebSocket connection
			g_http_receive = http_receive
		}
	}
}

@[export: 'cx_code_slot_json']
fn code_slot_json() {
	code_slot_install('json', json_stdlib_builtin)
}

@[export: 'cx_code_slot_re']
fn code_slot_re() {
	code_slot_install('re', re_stdlib_builtin)
	// the schema validators' pattern tests (schema.md S008, validate.md §4.4):
	// direct outside the kit; in it, through these hooks, so RE2 links only with this
	// slot, which cx build links for every closure that can validate against
	// a schema (build_closure_fill, cx-private#2008)
	$if cx_kit ? {
		cx.schema_pattern_match_install(cx.re2_full_match)
		g_validate_pattern_match = validate_pattern_full_match
		// and the join over re:find-all-text written in place (eval_call,
		// cx-examples#249), which the core evaluator reads
		g_re_join_find_all_text = re_join_find_all_text
	}
}

@[export: 'cx_code_slot_csv']
fn code_slot_csv() {
	code_slot_install('csv', csv_stdlib_builtin)
	// csv:rows-with-schema's pull hook and the pattern tests of a load of its rows into columns
	// (fused_load_part, fused_load_cast_col): direct outside the kit; in it, through these
	// pointers, so the walker and RE2 link only with this slot (cx-private#2008)
	$if cx_kit ? {
		g_host_pull_csv_schema = csv_schema_rows_pull
		g_fused_pat = FusedPatternOps{
			acquire: fused_pat_acquire_re2
			release: fused_pat_release_re2
			match:   fused_pat_match_re2
			text:    fused_pat_text_re2
			check:   fused_pat_check_re2
		}
	}
}

// FusedPatternOps is RE2 as a load of csv:rows-with-schema's rows into columns reads a declared
// pattern (fused_load_part, fused_load_cast_col; csv.md §3.1, columnar.md §4.4): a handle acquired
// once per range, a whole-field test on a field's bytes, its release, a one-off test on a text, and
// the check that a declared pattern compiles.
// In the link kit the csv slot sets g_fused_pat; unset, a load with a pattern bails and the walker
// answers — which cannot happen, as only csv:rows-with-schema, a csv name, declares one.
struct FusedPatternOps {
	acquire fn (string) ?&cx.Re2Cached        = unsafe { nil }
	release fn (mut cx.Re2Cached)             = unsafe { nil }
	match   fn (&cx.Re2Cached, &u8, int) bool = unsafe { nil }
	text    fn (string, string) ?bool         = unsafe { nil }
	check   fn (string) !                     = unsafe { nil }
}

__global g_fused_pat = FusedPatternOps{}

fn fused_pat_acquire_re2(p string) ?&cx.Re2Cached {
	return cx.re2_cache_acquire(p, cx.Re2Flags{}) or { return none }
}

fn fused_pat_release_re2(mut e cx.Re2Cached) {
	cx.re2_cache_release(mut e)
}

fn fused_pat_match_re2(e &cx.Re2Cached, p &u8, n int) bool {
	return cx.re2_full_match_bytes(e, p, n)
}

fn fused_pat_text_re2(p string, t string) ?bool {
	return cx.re2_full_match_flags(p, cx.Re2Flags{}, t) or { return none }
}

fn fused_pat_check_re2(p string) ! {
	cx.re2_validate(p, cx.Re2Flags{})!
}

// fused_pat_check refuses a pattern that does not compile (csv_schema_forms, which the load
// reads its plan from as the walker does).
fn fused_pat_check(p string) ! {
	$if cx_kit ? {
		if isnil(g_fused_pat.check) {
			return error('the csv slot is not linked')
		}
		g_fused_pat.check(p)!
	} $else {
		fused_pat_check_re2(p)!
	}
}

// fused_pat_acquire .. fused_pat_text: the RE2 calls of a load into columns, direct outside the
// kit and through g_fused_pat in it (none / false when the csv slot is not linked).
fn fused_pat_acquire(p string) ?&cx.Re2Cached {
	$if cx_kit ? {
		if isnil(g_fused_pat.acquire) {
			return none
		}
		return g_fused_pat.acquire(p)
	} $else {
		return fused_pat_acquire_re2(p)
	}
}

fn fused_pat_release(mut e cx.Re2Cached) {
	$if cx_kit ? {
		if !isnil(g_fused_pat.release) {
			g_fused_pat.release(mut e)
		}
	} $else {
		fused_pat_release_re2(mut e)
	}
}

@[inline]
fn fused_pat_match(e &cx.Re2Cached, p &u8, n int) bool {
	$if cx_kit ? {
		return !isnil(g_fused_pat.match) && g_fused_pat.match(e, p, n)
	} $else {
		return fused_pat_match_re2(e, p, n)
	}
}

fn fused_pat_text(p string, t string) ?bool {
	$if cx_kit ? {
		if isnil(g_fused_pat.text) {
			return none
		}
		return g_fused_pat.text(p, t)
	} $else {
		return fused_pat_text_re2(p, t)
	}
}

@[export: 'cx_code_slot_url']
fn code_slot_url() {
	code_slot_install('url', url_stdlib_builtin)
}

@[export: 'cx_code_slot_crypto']
fn code_slot_crypto() {
	code_slot_install('crypto', crypto_stdlib_builtin)
}

@[export: 'cx_code_slot_openpgp']
fn code_slot_openpgp() {
	code_slot_install('openpgp', openpgp_stdlib_builtin)
}

@[export: 'cx_code_slot_geo']
fn code_slot_geo() {
	code_slot_install('geo', geo_stdlib_builtin)
}

@[export: 'cx_code_slot_graph']
fn code_slot_graph() {
	code_slot_install('graph', graph_stdlib_builtin)
}

@[export: 'cx_code_slot_mime']
fn code_slot_mime() {
	code_slot_install('mime', mime_stdlib_builtin)
}

@[export: 'cx_code_slot_validate']
fn code_slot_validate() {
	code_slot_install('validate', validate_stdlib_builtin)
}

@[export: 'cx_code_slot_html']
fn code_slot_html() {
	code_slot_install('html', html_stdlib_builtin)
}

@[export: 'cx_code_slot_i18n']
fn code_slot_i18n() {
	code_slot_install('i18n', i18n_stdlib_builtin)
}

@[export: 'cx_code_slot_locale']
fn code_slot_locale() {
	code_slot_install('locale', locale_stdlib_builtin)
}

@[export: 'cx_code_slot_ft']
fn code_slot_ft() {
	code_slot_install('ft', ft_stdlib_builtin)
	$if cx_kit ? {
		g_ft_env = ft_stdlib_builtin_env
	}
}

// CodecParseWithOptsHook is cx.codec_parse_node_with_opts's shape: a codec's
// parse under a parse policy (codec.md §3.2).
type CodecParseWithOptsHook = fn (name string, src string, opts cx.CodecOpts) !cx.Node

// g_codec_parse_with_opts is cx.codec_parse_node_with_opts in the link kit
// (codec_registry_dispatch's `<fmt>-parse-with-opts` arm), set by the xml
// codec's hook installer (codec_hook_xml); nil when the closure names no xml
// (cx-private#2008). The codec slot is always installed, and its with-opts
// arm called the XML reader directly, so every executable linked it.
__global g_codec_parse_with_opts = CodecParseWithOptsHook(unsafe { nil })

// codec_hook_symbols answers, for the codecs a closure names (cx build's
// build_codecs_needed), the installers of code's hooks that belong to them:
// cx_code_codec_hook_xml for xml. OUT's cx_code_fill calls them beside the
// slots' installers (cx-private#2008).
pub fn codec_hook_symbols(codecs map[string]bool) []string {
	mut out := []string{}
	if 'xml' in codecs {
		out << 'cx_code_codec_hook_xml'
	}
	return out
}

// The schema validator (cx-core-data schema_validate.v) in the link kit: the
// type guard `[:T …]` (match_type_guard), the `[of T]` membership test
// (of_membership_violation) and a registered .cxs schema
// (schema_validate_value_text) reach it through these hooks, which
// codec_hook_validator sets; cx build fills it for a closure that can validate
// (build_validates_schemas, a platform pack, a cx.lock that pins schemas, or a
// module resolved at run time), as it fills the re slot for the validators'
// pattern facet. Each call site resolves a schema in scope first, so a closure
// that can name none never reaches them; an unset hook answers as no schema
// does. Called by name, the validator was in every executable (cx-private#2008).
type SchemaShapeMatchesHook = fn (schema_text string, type_name string, e cx.Element) !bool

type ValidateNodeAgainstTypeHook = fn (schema_text string, type_name string, n cx.Node) ![]cx.Diagnostic

type ValidateDocHook = fn (doc cx.Document, schema_text string, opts cx.ValidateOptions) !cx.ValidationReport

__global g_schema_shape_matches = SchemaShapeMatchesHook(unsafe { nil })
__global g_validate_node_against_type = ValidateNodeAgainstTypeHook(unsafe { nil })
__global g_validate_doc = ValidateDocHook(unsafe { nil })

// StrictLintHook is cx_text_lint's shape: `--strict`'s exhaustiveness check
// (CX-L009, code.md §8.2) over a module's text and its schemas in scope.
type StrictLintHook = fn (src string, opts cx.LintOptions) ![]cx.Finding

// g_strict_lint is cx.cx_text_lint in the link kit (enforce_strict_exhaustiveness),
// set with the validator's hooks (codec_hook_validator): the check runs only
// over a schema in scope, and a closure that can name one links the validator
// (build_validates_schemas, a cx.lock that pins schemas, a platform pack, a
// module resolved at run time). Called by name, the whole Ring-0 linter was
// in every executable (cx-private#2008).
__global g_strict_lint = StrictLintHook(unsafe { nil })

fn schema_validate_node_against_type(schema_text string, type_name string, n cx.Node) ![]cx.Diagnostic {
	$if cx_kit ? {
		if isnil(g_validate_node_against_type) {
			return error('no schema validator in this executable')
		}
		return g_validate_node_against_type(schema_text, type_name, n)
	} $else {
		return cx.validate_node_against_type(schema_text, type_name, n)
	}
}

fn schema_validate_doc(doc cx.Document, schema_text string) !cx.ValidationReport {
	$if cx_kit ? {
		if isnil(g_validate_doc) {
			return error('no schema validator in this executable')
		}
		return g_validate_doc(doc, schema_text, cx.ValidateOptions{})
	} $else {
		return cx.validate(doc, schema_text)
	}
}

// strict_exhaustiveness_lint runs the Ring-0 exhaustiveness checker (CX-L009)
// over src against the schemas in scope; in the link kit through
// g_strict_lint, which an executable that cannot name a schema leaves unset
// (its schema scope is empty, so --strict has nothing to check).
fn strict_exhaustiveness_lint(src string, schemas []cx.LintSchema) ![]cx.Finding {
	opts := cx.LintOptions{
		only:    'CX-L009'
		schemas: schemas
	}
	$if cx_kit ? {
		if isnil(g_strict_lint) {
			return []cx.Finding{}
		}
		return g_strict_lint(src, opts)
	} $else {
		return cx.cx_text_lint(src, opts)
	}
}

// validator_hook_symbols answers the validator's installer for a closure that
// can validate (cx build's own decision, the one that links the re slot).
pub fn validator_hook_symbols(validates bool) []string {
	return if validates { ['cx_code_codec_hook_validator'] } else { []string{} }
}

// native_gen_hook_symbols answers the native tier's generator installer
// (cx_native_gen_install, native_backend_notd_wasm32_emcc.v) when a closure can
// make a compiled def: a def, a lambda, a loop, a reduce, a for-comprehension, a
// yield or a par body, the forms the compiled tree is made for (eval_def,
// eval_loop, eval_reduce_directive, eval_for_comp_body, compiled_yield_of).
// OUT's cx_code_fill calls it beside the slots (cx-private#2008).
pub fn native_gen_hook_symbols(compiles bool) []string {
	return if compiles { ['cx_native_gen_install'] } else { []string{} }
}

// for_fused_hook_symbols answers the fused for-comprehension passes' installer
// (cx_code_for_fused_install) when a closure writes [?for (cx-private#2008).
pub fn for_fused_hook_symbols(fors bool) []string {
	return if fors { ['cx_code_for_fused_install'] } else { []string{} }
}

@[export: 'cx_code_codec_hook_validator']
fn codec_hook_validator() {
	$if cx_kit ? {
		g_schema_shape_matches = cx.schema_type_shape_matches
		g_validate_node_against_type = cx.validate_node_against_type
		g_validate_doc = cx.validate
		g_strict_lint = cx.cx_text_lint
	}
}

@[export: 'cx_code_codec_hook_xml']
fn codec_hook_xml() {
	$if cx_kit ? {
		g_codec_parse_with_opts = cx.codec_parse_node_with_opts
	}
}

// SimilarCompareHook is similar_compare's shape: the `~` operator's scoring.
type SimilarCompareHook = fn (a cx.Node, b cx.Node, pred cx.Node) cx.Node

// g_similar_compare is similar_compare in the link kit (eval_operator_element's
// `~`), set by the similar slot's installer; nil when the slot is not linked
// (cx-private#2008).
__global g_similar_compare = SimilarCompareHook(unsafe { nil })

// g_cx_module_env is cx_module_stdlib_builtin_env in the link kit
// (dispatch_call_fallback's cx module arm), set by the Ring-1 cxmod pack's
// installer (ring1_cxmod, ring1_register.v); nil when the pack is not linked
// (cx-private#2008).
__global g_cx_module_env = Ring2BuiltinEnv(unsafe { nil })

// g_table_env is table_stdlib_builtin_env in the link kit (the table arm of
// dispatch_call_fallback and try_stdlib_builtin_env), set by the Ring-1 table
// pack's installer (ring1_table, ring1_register.v); nil when the pack is not
// linked (cx-private#2008).
__global g_table_env = Ring2BuiltinEnv(unsafe { nil })

// g_ft_env, g_log_env, g_test_env, g_prof_env and g_sched_env are the env
// arms of ft, log, test, prof and sched in the link kit (dispatch_call_fallback
// and try_stdlib_builtin_env; each answers only its own `<family>-` names),
// set by their slots' installers; nil when the slot is not linked. Called by
// name, they linked every one of them, and the timers' arming and restore
// behind sched's, into every executable (cx-private#2008).
__global g_ft_env = Ring2BuiltinEnv(unsafe { nil })
__global g_log_env = Ring2BuiltinEnv(unsafe { nil })
__global g_test_env = Ring2BuiltinEnv(unsafe { nil })
__global g_prof_env = Ring2BuiltinEnv(unsafe { nil })
__global g_sched_env = Ring2BuiltinEnv(unsafe { nil })

// g_io_env is io_stdlib_builtin_env in the link kit (the io arm of
// dispatch_call_fallback and try_stdlib_builtin_env: the handle-producing
// verbs stamp their handle closeable), set by the io slot's installer
// (code_slot_io); nil when the slot is not linked (cx-private#2008).
__global g_io_env = Ring2BuiltinEnv(unsafe { nil })

@[export: 'cx_code_slot_similar']
fn code_slot_similar() {
	code_slot_install('similar', similar_stdlib_builtin)
	$if cx_kit ? {
		g_similar_compare = similar_compare
	}
}

@[export: 'cx_code_slot_log']
fn code_slot_log() {
	$if !cx_no_pack_log ? {
		code_slot_install('log', log_stdlib_builtin)
		$if cx_kit ? {
			g_log_env = log_stdlib_builtin_env
		}
	}
}

@[export: 'cx_code_slot_test']
fn code_slot_test() {
	code_slot_install('test', test_stdlib_builtin)
	$if cx_kit ? {
		g_test_env = test_stdlib_builtin_env
	}
}

@[export: 'cx_code_slot_io']
fn code_slot_io() {
	$if !cx_no_pack_io ? {
		code_slot_install('io', io_stdlib_builtin)
		$if cx_kit ? {
			g_io_env = io_stdlib_builtin_env
		}
	}
}

@[export: 'cx_code_slot_prof']
fn code_slot_prof() {
	code_slot_install('prof', prof_stdlib_builtin)
	$if cx_kit ? {
		g_prof_env = prof_stdlib_builtin_env
	}
}

@[export: 'cx_code_slot_process']
fn code_slot_process() {
	$if !cx_no_pack_process ? {
		code_slot_install('process', process_stdlib_builtin)
	}
}

@[export: 'cx_code_slot_ffi']
fn code_slot_ffi() {
	$if !cx_no_pack_ffi ? {
		code_slot_install('ffi', ffi_stdlib_builtin)
	}
}

@[export: 'cx_code_slot_sched']
fn code_slot_sched() {
	$if !cx_no_pack_sched ? {
		code_slot_install('sched', sched_stdlib_builtin)
		$if cx_kit ? {
			g_sched_env = sched_stdlib_builtin_env
		}
	}
}

@[export: 'cx_code_slot_term']
fn code_slot_term() {
	$if !cx_no_pack_term ? {
		code_slot_install('term', term_stdlib_builtin)
	}
}

@[export: 'cx_code_slot_jsonschema']
fn code_slot_jsonschema() {
	code_slot_install('jsonschema', jsonschema_stdlib_builtin)
}

@[export: 'cx_code_slot_graphql']
fn code_slot_graphql() {
	code_slot_install('graphql', graphql_stdlib_builtin)
}

@[export: 'cx_code_slot_soap']
fn code_slot_soap() {
	code_slot_install('soap', soap_stdlib_builtin)
}

@[export: 'cx_code_slot_ws']
fn code_slot_ws() {
	code_slot_install('ws', ws_stdlib_builtin)
}
// ForFusedHook is eval_for_comp_fused_any's shape.
type ForFusedHook = fn (f cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) !(cx.Node, bool)

// g_for_fused is eval_for_comp_fused_any in the link kit (eval_for_comp_body),
// set by cx_code_for_fused_install; nil when the executable does not link the
// fused passes: cx build links them for a closure that writes [?for, so an
// executable whose closure writes none links no fused aggregation, list, join
// or projection pass (cx-private#2008).
__global g_for_fused = ForFusedHook(unsafe { nil })

// eval_for_comp_fused_any runs the first fused pass that takes the
// comprehension: (its answer, true); (_, false) — the walker runs it.
fn eval_for_comp_fused_any(f cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) !(cx.Node, bool) {
	// cx-core-data#83: one field of a shaped record list's records, read as its column
	// (fused_project.v) in its own frame, a bare return; -1 — the walker runs it
	if f.clauses.len == 1 && for_comp_fused_project_field(&f, mut env) >= 0 {
		return eval_for_comp_fused_project(&f, mut env, mut pr)!, true
	}
	// cx-core-code#269: the present, not-null cells of one field of a shaped record list's records
	// ([= $w [$m:get $r "F"]] [where [!= $w null]] [yield $w]; fused_project.v), its own frame
	if f.clauses.len == 3 && for_comp_fused_present_field(&f, mut env) >= 0 {
		return eval_for_comp_fused_present(&f, mut env, mut pr)!, true
	}
	// cx-core-code#161 / cx-core-data#77: a grouped comprehension over a CSV file's rows runs as
	// one fused pass over the file's chunks (fused_for_*.v); none — the walker runs it
	// cx-core-code#251: a comprehension with a [join] is tried by the grouped pass over a list
	// alone (fused_list_join.v); every other pass would read the join as a nested walk
	if f.clauses.any(it.join) {
		if f.clauses.len > 2 && f.clauses[0].kind == .generator {
			r, ran := eval_for_comp_fused_list(f, mut env, mut pr)!
			if ran {
				return r, true
			}
		}
		// a selection with inner [join]s (fused_select.v)
		if f.clauses.len >= 2 && f.clauses[0].kind == .generator {
			r, ran := eval_for_comp_fused_select(f, mut env, mut pr)!
			if ran {
				return r, true
			}
		}
		// cx-platform-store#93: [join]s + [order-by] + [take N] answer from the rows that can
		// reach the N — the walker over narrowed sources (fused_topn_narrow.v)
		if f.clauses[0].kind == .generator {
			r, ran := eval_for_comp_fused_topn(f, mut env)!
			if ran {
				return r, true
			}
		}
		return cx.Node{}, false
	}
	// cx-core-code#272: a grouping with no clause before its [group-by] ([in $o $orders]
	// [group-by $o.k] [yield ($key, true)]: TPC-H q22's buyers) is two clauses — the grouped pass
	// over a list takes it as it takes a longer one
	if f.clauses.len == 2 && f.clauses[0].kind == .generator && f.clauses[1].kind == .group_by {
		r, ran := eval_for_comp_fused_list(f, mut env, mut pr)!
		if ran {
			return r, true
		}
		return cx.Node{}, false
	}
	// cx-core-code#339 P7 (LEVERS U1): [in $g LIST] [in $v $g.F] yielding a record of $g's fields
	// and $v, over a shaped record list, answers its columns directly (fused_unnest.v)
	if f.clauses.len == 2 && f.clauses[0].kind == .generator && f.clauses[1].kind == .generator {
		r, ran := eval_for_comp_fused_unnest(f, mut env, mut pr)!
		if ran {
			return r, true
		}
		return cx.Node{}, false
	}
	if f.clauses.len > 2 && f.clauses[0].kind == .generator {
		r, ran := eval_for_comp_fused_value(f, mut env, mut pr)!
		if ran {
			return r, true
		}
		r2, ran2 := eval_for_comp_fused_list(f, mut env, mut pr)!
		if ran2 {
			return r2, true
		}
		r3, ran3 := eval_for_comp_fused_join(f, mut env, mut pr)!
		if ran3 {
			return r3, true
		}
		// cx-platform-store#107: a single-table [order-by] ([drop])? [take N] answers from the best
		// D + N rows on the bounded heap, then the walker over those rows (fused_topn_narrow.v)
		r4, ran4 := eval_for_comp_fused_topn(f, mut env)!
		if ran4 {
			return r4, true
		}
	}
	return cx.Node{}, false
}

// cx_code_for_fused_install sets g_for_fused: OUT's cx_code_fill calls it for
// a closure that writes [?for (for_fused_hook_symbols), the kit's weak fill
// (code_fill_every) always.
@[export: 'cx_code_for_fused_install']
fn for_fused_install() {
	$if cx_kit ? {
		g_for_fused = eval_for_comp_fused_any
	}
}

// dir_ext_names are the directives eval_directive_ext evaluates: the
// concurrency (channels, workers, select, async), resilience (fallback, retry,
// timeout, circuit-breaker, rate-limit, bulkhead, sleep) and test directives.
pub const dir_ext_names = ['fallback', 'retry', 'timeout', 'circuit-breaker', 'rate-limit', 'bulkhead', 'sleep', 'channel', 'subscribe', 'monitor', 'send', 'receive', 'try-send', 'try-receive', 'close', 'worker', 'worker-handle', 'wait-for', 'cancel', 'check-cancel', 'select', 'async', 'await', 'await-all', 'await-any', 'await-race', 'test-clock', 'test-counter', 'test-always-err', 'test-err-then-ok', 'test-cb-open', 'test-rate-limited', 'test-bulkhead-full', 'test-concurrent', 'test-single-use-iter', 'test-closeable', 'test-close-log', 'test-current-scope']

// DirExtHook is eval_directive_ext's shape.
type DirExtHook = fn (d cx.ProgramDirective, mut env MatchEnv) !(cx.Node, bool)

// g_dir_ext is eval_directive_ext in the link kit (eval_directive's else arm),
// set by cx_code_dir_ext_install; nil when the executable does not link them:
// cx build links them for a closure that writes one of dir_ext_names, or that
// can build a directive at run time ([?eval], [?quote]), or is remote, so an
// executable whose closure writes none links no channel, worker, scheduler,
// resilience or test directive; one met anyway refuses CXER0136
// (cx-private#2008).
__global g_dir_ext = DirExtHook(unsafe { nil })

// cx_code_dir_ext_install sets g_dir_ext: OUT's cx_code_fill calls it for a
// closure that writes one of the directives (dir_ext_hook_symbols), the kit's
// weak fill (code_fill_every) always.
@[export: 'cx_code_dir_ext_install']
fn dir_ext_install() {
	$if cx_kit ? {
		g_dir_ext = eval_directive_ext
	}
}

// dir_ext_hook_symbols answers the installer of the concurrency, resilience
// and test directives when the closure's directive names (source_directive_names)
// hold one of them, [?eval] or [?quote], or every is set (a remote closure).
pub fn dir_ext_hook_symbols(dirs map[string]bool, every bool) []string {
	mut need := every || dirs['eval'] || dirs['quote']
	for n in dir_ext_names {
		if dirs[n] {
			need = true
		}
	}
	return if need { ['cx_code_dir_ext_install'] } else { []string{} }
}
