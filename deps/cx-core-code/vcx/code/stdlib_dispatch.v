@[has_globals]
module code

import cx

// stdlib_dispatch.v — native-primitive dispatch for cx-stdlib modules.
//
// Many cx-stdlib functions cannot be expressed as pure CX `[?def]`
// bodies (regex, hashing, time, random, OS-path/glob, byte codecs, …).
// Their bodies bottom out in native primitives implemented in V. Rather
// than crowd the language-core `invoke_builtin` set, each module
// contributes its primitives in its own `vcx/code/stdlib_<mod>.v` file
// as a function `<mod>_stdlib_builtin(name, args) ?cx.Node`. A RING-1
// module of `code` adds one line to the chain below; a module that lives in
// a PRODUCT registers its dispatcher from its own init() through
// register_stdlib_builtin (stdlib_builtin_registry.v, RULED: D71a) and the
// chain probes that registry at one position; a platform pack registers via
// its `*_register.v` into the I3 registry probe (cx_partition.md §3 — the
// evaluator holds no direct reference to a product's dispatchers).
//
// `stdlib_builtin` is consulted by `dispatch_call` AFTER the core
// `invoke_builtin` set, so a core builtin always wins on a name clash.
// A module function reached here is always called in the qualified
// `prefix/fn(args)` call form (the bundle bodies use call syntax), so
// these primitives never need `builtin_dispatchable` registration.
//
// NOTE on filenames: V treats a trailing `_<word>.v` suffix as a
// conditional-compilation platform/arch guard and may EXCLUDE the file
// from the build (this file was originally `stdlib_native.v`, silently
// dropped because `native` was read as a guard). Per-module files like
// `stdlib_path.v` / `stdlib_bytes.v` are safe (path/bytes are not
// platform words); avoid `_native` / `_test` / OS / arch suffixes.
//
// stdlib_builtin is the chain HEAD: it brackets the module chain with the
// R-A8 (#955) operand-kind fault slot. The slot is cleared here so a
// recorded fault can only ever describe THIS dispatch, and an end-of-chain
// miss with a fault standing is converted into the CXER0100 err naming the
// function as written (see stdlib_operand_fault.v). A miss with no fault
// standing still returns `none` — "this dispatcher does not own this name"
// — so the `E_NO_CALLABLE` / `no callable "…"` lane is untouched.
fn stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	return stdlib_builtin_r(name, args, BuiltinRoute{})
}

// stdlib_builtin_r is stdlib_builtin with the name's route (builtin_route.v):
// a kept route carries the family's slots and whether a product registered
// the family, so the chain looks neither up again (cx-core-code#383 P2)
fn stdlib_builtin_r(name string, args []cx.Node, route BuiltinRoute) ?cx.Node {
	clear_operand_fault()
	if e := effect_point_arity_refusal(name, args) {
		return e
	}
	if r := stdlib_builtin_chain(name, args, route) {
		return r
	}
	if e := operand_fault_err(name, args) {
		return e
	}
	return none
}

// stdlib_builtin_chain asks code's dispatchers in order. In the link kit (-d
// cx_kit, cx-private#2008 slice 2.2) they sit in the slot table
// (stdlib_slots.v), so an executable links only the slots its program's
// closure names; everywhere else the chain calls them directly.
fn stdlib_builtin_chain(name string, args []cx.Node, route BuiltinRoute) ?cx.Node {
	$if cx_kit ? {
		return stdlib_builtin_chain_kit(name, args)
	} $else {
		return stdlib_builtin_chain_every(name, args, route)
	}
}

// stdlib_builtin_chain_every is the chain outside the kit: every dispatcher,
// called by name, in the order code_slots (stdlib_slots.v) lists them.
fn stdlib_builtin_chain_every(name string, args []cx.Node, route BuiltinRoute) ?cx.Node {
	if g_br_probe {
		g_br_every++
	}
	// cx-private#1886: an io- name is asked of io first — it sat behind some
	// thirty module probes, each a string match, on every line fasta wrote
	$if !cx_no_pack_io ? {
		if name.starts_with('io-') {
			br_count()
			if r := io_stdlib_builtin(name, args) {
				return r
			}
		}
	}
	// cx-examples#301: a sql- name is the db pack's alone (no Ring-1 module
	// here answers one), so it is asked of the Ring-2 registry first, as io-
	// is of io — it sat behind some thirty module probes, about 5 % of a
	// primary-key SELECT round trip
	if name.starts_with('sql-') {
		br_count()
		if r := ring2_stdlib_builtin(name, args) {
			return r
		}
	}
	// cx-private#1869 (cx-examples#296, JSON 1 KB parse): a json- name is
	// json's alone (no module ahead of it in the chain answers one — the name
	// sets are disjoint), so it is asked of json first, as io- and sql- are:
	// it sat behind some thirty module probes, about 6 % of a 1 KB parse
	// call. A json- name json does not own falls through to the chain as
	// before.
	if name.starts_with('json-') {
		br_count()
		if r := json_stdlib_builtin(name, args) {
			return r
		}
	}
	// cx-core-code#383: the slots whose declared families hold this name's
	// (code_slots: a built executable links a slot by them, and
	// test_code_slots_answer_only_their_families holds each dispatcher to them)
	// — an answered name was put to those and to the always-probed entries
	// only, in chain order, instead of every module's match on every call
	// (~4.5 % of a pure-cx validation pass)
	// (a kept route read them once: cx-core-code#383 P2)
	sm := if route.known { route.slots } else { stdlib_name_slots(name) }
	// cx-core-code#456: a name whose prefix no ring-2 pack declared (`re-`,
	// `cx:parse`) found no bucket, so ring2_stdlib_builtin put it to EVERY
	// pack, in pass 0 ahead of the code slots and the codec that answer it:
	// every pack's dispatcher was read for each `re-group` a connector call
	// makes (377 asks in connector 61's graded run, and their code made
	// resident). Such a name is put to the packs after the code's own
	// dispatchers have missed it — the same packs, the same answer for a name
	// only a pack answers; a name with a declared prefix is asked in place
	ring2_late := ring2_name_prefix(name) !in g_ring2_by_prefix
	// pass 0 asks the family's slots and the always-probed entries; a name it
	// leaves unanswered (a dispatcher that answers outside its declared
	// families: re's `map-get` stand-in) goes to the other slots in pass 1,
	// in chain order — what a miss cost before, never more
	for pass in 0 .. 2 {
		gate := if pass == 0 { sm } else { ~sm }
		// ── module primitive chains (one `if r := <mod>_stdlib_builtin…` per
		//    module is inserted here as each module lands) ─────────────────
		if stdlib_slot_on(gate, 0) {
			if r := math_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 1) {
			if r := strings_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 2) {
			if r := bytes_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 3) {
			if r := zip_stdlib_builtin(name, args) { return r }
		}
		// xlsx — the spreadsheet codec (cx-core-code#157): Ring 1; the pure codec
		// verbs answer in every profile, the handle verbs are the io pack's twins.
		if stdlib_slot_on(gate, 4) {
			if r := xlsx_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 5) {
			if r := oidc_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 6) {
			if r := tar_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 7) {
			if r := scim_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 8) {
			if r := saml_stdlib_builtin(name, args) { return r }
		}
		// sasl — the SASL mechanism registry and framing codec smtp and imap
		// share. Ring 1 and pure, so it is code's own and dispatches HERE, in every
		// profile the embed one included (RULED: D76c); smtp and imap left for
		// cx-platform-mail and reach the chain through the registry below.
		if stdlib_slot_on(gate, 9) {
			if r := sasl_stdlib_builtin(name, args) { return r }
		}
		// set — the key-set natives of cx-stdlib/set (RULED: SETB-1): Ring 1 and
		// pure, one hashed pass per operand; the closure's loop is set.cx's own.
		if stdlib_slot_on(gate, 10) {
			if r := set_stdlib_builtin(name, args) { return r }
		}
		// heap — cx-stdlib/heap's persistent priority queue (gap-262, cx-private#1818
		// §43; RULED: GAPS-1): Ring 1 and pure; the key is applied by heap.cx.
		if stdlib_slot_on(gate, 11) {
			if r := heap_stdlib_builtin(name, args) { return r }
		}
		// pdf — cx-stdlib/pdf's text extraction (cx-private#1833, gap-042; RULED:
		// STREAM-1): Ring 1 and pure.
		if stdlib_slot_on(gate, 12) {
			if r := pdf_stdlib_builtin(name, args) { return r }
		}
		// image — cx-stdlib/image's derivatives (cx-home/cx-core-code#112; RULED:
		// STREAM-1): Ring 1 and pure.
		if stdlib_slot_on(gate, 13) {
			if r := image_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 14) {
			if r := pdf_write_builtin(name, args) { return r }
		}
		// PRODUCT families (RULED: D71a, RS-19, RS-18): a product's
		// `<family>_stdlib_builtin` is installed by the product's own init()
		// through register_stdlib_builtin and probed HERE, the position the
		// named smtp / imap calls held, so no name moves in the chain and
		// `code` names no product (stdlib_builtin_registry.v). A family no module
		// registered answers `none` and the name is refused by name at the end.
		// (a kept route of an unregistered family skips it: #383 P2)
		if pass == 0 && (!route.known || route.reg) {
			br_count()
			if r := registered_stdlib_builtin(name, args) { return r }
		}
		// email — the RFC 5322/MIME codec. Ring 1 since #1427 (RULED: 1427-d):
		// a pure codec that imports nothing from the platform half, so it
		// dispatches HERE rather than through the Ring-2 registry, and an
		// artifact built without the platform half still parses a message.
		if stdlib_slot_on(gate, 16) {
			if r := email_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 17) {
			if r := path_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 18) {
			if r := hash_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 19) {
			if r := diagram_stdlib_builtin(name, args) { return r }
		}
		// Ring-1 local-effect packs (§4; I4 profile gates): each chain entry is
		// compiled out with its pack (`-d cx_no_pack_<name>`), so an excluded
		// pack's names fall through to the undefined-callable refusal — the same
		// not-in-subset class as Ring-2 names in a platform-less artifact.
		$if !cx_no_pack_env ? {
			if stdlib_slot_on(gate, 20) {
				if r := env_stdlib_builtin(name, args) { return r }
			}
		}
		$if !cx_no_pack_random ? {
			if stdlib_slot_on(gate, 21) {
				if r := random_stdlib_builtin(name, args) { return r }
			}
		}
		if stdlib_slot_on(gate, 22) {
			if r := uuid_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 23) {
			if r := format_stdlib_builtin(name, args) { return r }
		}
		// time splits by effect (RULED: TIMEP-1): the clock-free half answers in
		// every profile, and only the six clock reads are the pack. A short call
		// is refused before either arm indexes its arguments (cx-core-code#180).
		if pass == 0 && name.starts_with('time-') {
			if e := time_arity_refusal(name, args) { return e }
		}
		if stdlib_slot_on(gate, 25) {
			if r := time_pure_stdlib_builtin(name, args) { return r }
		}
		$if !cx_no_pack_time ? {
			if stdlib_slot_on(gate, 26) {
				if r := time_clock_stdlib_builtin(name, args) { return r }
			}
		}
		// Ring-2 packs (store/sql/redis/net/http/bus/journal/fabric/
		// session/authz/did/vc/xap/xap-dist/xsp/xsp-auth/flow) dispatch
		// through the I3 registry — registered at init by ring2_register.v,
		// probed once here in the pre-split chain order (entries are
		// name-gated and pack name-sets disjoint, so the collapsed position
		// is behavior-identical; see ring_registry.v). `flow` contributes the
		// single env-aware name `flow-perform` (flow_stdlib_builtin,
		// vcx/platform/coordination.v — #1265 W1, RULED: 1265-PB-1): the rest
		// of cx-platform/flow is pure CX in the bundle.
		if pass == 0 && !ring2_late {
			br_count()
			if r := ring2_stdlib_builtin(name, args) { return r }
		}
		// http CLIENT pack (Ring 1, §4 cli profile — seam H): the serve half
		// registers via ring2_register.v; name sets are disjoint, so sitting
		// after the registry probe is behavior-identical.
		$if !cx_no_pack_http_client ? {
			if stdlib_slot_on(gate, 28) {
				if r := http_client_stdlib_builtin(name, args) { return r }
			}
		}
		if stdlib_slot_on(gate, 29) {
			if r := json_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 30) {
			if r := re_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 31) {
			if r := csv_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 32) {
			if r := url_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 33) {
			if r := crypto_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 34) {
			if r := openpgp_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 35) {
			if r := geo_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 36) {
			if r := graph_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 37) {
			if r := mime_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 38) {
			if r := validate_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 39) {
			if r := html_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 40) {
			if r := i18n_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 41) {
			if r := locale_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 42) {
			if r := ft_stdlib_builtin(name, args) { return r }
		}
		if stdlib_slot_on(gate, 43) {
			if r := similar_stdlib_builtin(name, args) { return r }
		}
		$if !cx_no_pack_log ? {
			if stdlib_slot_on(gate, 44) {
				if r := log_stdlib_builtin(name, args) { return r }
			}
		}
		if stdlib_slot_on(gate, 45) {
			if r := test_stdlib_builtin(name, args) { return r }
		}
		$if !cx_no_pack_io ? {
			if stdlib_slot_on(gate, 46) {
				if r := io_stdlib_builtin(name, args) { return r }
			}
		}
		if stdlib_slot_on(gate, 47) {
			if r := prof_stdlib_builtin(name, args) { return r }
		}
		$if !cx_no_pack_process ? {
			if stdlib_slot_on(gate, 48) {
				if r := process_stdlib_builtin(name, args) { return r }
			}
		}
		// cx-core-code#185: cx-stdlib/ffi, its own pack (out of the embed profile)
		$if !cx_no_pack_ffi ? {
			if stdlib_slot_on(gate, 49) {
				if r := ffi_stdlib_builtin(name, args) { return r }
			}
		}
		$if !cx_no_pack_sched ? {
			if stdlib_slot_on(gate, 50) {
				if r := sched_stdlib_builtin(name, args) { return r }
			}
		}
		$if !cx_no_pack_term ? {
			if stdlib_slot_on(gate, 51) {
				if r := term_stdlib_builtin(name, args) { return r }
			}
		}
		if stdlib_slot_on(gate, 52) {
			if r := jsonschema_stdlib_builtin(name, args) { return r }
		}
		// graphql — the GraphQL CLIENT codec (#1429, RULED: GQL-1, 1430-c). Ring 1
		// and PURE in every def: it dispatches HERE rather than through the Ring-2
		// registry, so an artifact built without the platform half still parses a
		// document and reads a response envelope.
		if stdlib_slot_on(gate, 53) {
			if r := graphql_stdlib_builtin(name, args) { return r }
		}
		// soap — the SOAP codec (#1456, RULED: 1430-c). Ring 1 and PURE in every
		// def; it dispatches HERE, so an artifact built without the platform half
		// still reads an envelope and a fault.
		if stdlib_slot_on(gate, 54) {
			if r := soap_stdlib_builtin(name, args) { return r }
		}
		// ws — the RFC 6455 WebSocket FRAME codec (#1086/#1461, RULED: INT-19,
		// 1430-e). Ring 1 and PURE: the connection and the upgrade exchange are
		// http's, and only the frame lives here.
		if stdlib_slot_on(gate, 55) {
			if r := ws_stdlib_builtin(name, args) { return r }
		}
		// Registry-driven codec surface (cx/xml/yaml/toml/md + binary). Chained
		// LAST so a dedicated module (json/csv/url/html) wins any name clash.
		if pass == 0 {
			br_count()
			if r := codec_registry_dispatch(name, args) { return r }
		}
	}
	if ring2_late {
		br_count()
		return ring2_stdlib_builtin(name, args)
	}
	return none
}

// ── the family gate of the chain (cx-core-code#383) ─────────────────────────
// A builtin name's family is its segment before the first `-` (`format` of
// `format-number`), or the whole name when it has none (`sort`, `keys`: the
// bare names code_slot_bare_names declares as families). stdlib_name_slots
// answers the code_slots entries that declare that family as bits (bit i =
// code_slots[i]); stdlib_builtin_chain_every asks a module only when its bit
// is set. A family no slot declares (a product's, a Ring-2 pack's) sets no
// bit: such a name goes to the always-probed entries (registered, the time
// arity refusal, ring2, codec) as before.

// stdlib_slot_on answers whether bit I of the slot set SM is set
@[inline]
fn stdlib_slot_on(sm u64, i int) bool {
	if sm & (u64(1) << i) == 0 {
		return false
	}
	br_count()
	return true
}

// stdlib_name_family is NAME's family, a view into NAME (no copy)
@[inline]
fn stdlib_name_family(name string) string {
	i := name.index_u8(`-`)
	if i < 0 {
		return name
	}
	return unsafe { name.substr_unsafe(0, i) }
}

// stdlib_name_slots answers the slots declaring NAME's family
fn stdlib_name_slots(name string) u64 {
	if g_br_probe {
		g_br_name_slots++
	}
	return stdlib_family_slots()[stdlib_name_family(name)] or { u64(0) }
}

// g_stdlib_family_slots is the family -> slot bits map, built on first use and
// published once (as effect_point_min_arity is: a const map is built before
// main by every program, a built executable's start-up included)
__global g_stdlib_family_slots voidptr

fn stdlib_family_slots() map[string]u64 {
	p := C.atomic_load_ptr(unsafe { voidptr(&g_stdlib_family_slots) })
	if p != unsafe { nil } {
		return unsafe { *(&map[string]u64(voidptr(p))) }
	}
	// one bit a slot: the table holds at most 64 (a 65th would need a wider set)
	if code_slots.len > 64 {
		panic('cx: code_slots holds ${code_slots.len} slots; stdlib_name_slots sets 64 (cx-core-code#383)')
	}
	mut b := map[string]u64{}
	for i, s in code_slots {
		for f in s.families {
			b[f] = b[f] | (u64(1) << i)
		}
	}
	m := &map[string]u64{}
	unsafe {
		*m = b
	}
	C.atomic_store_ptr(unsafe { voidptr(&g_stdlib_family_slots) }, voidptr(m))
	return *m
}

// effect_point_min_arity — the fewest arguments each effect point of
// security.md §2.1 reads unconditionally (cx-core-code#25). Their native
// arms index args[0] / args[1] before any count check, so a call with too
// few arguments killed the process with a V panic instead of answering an
// [err] (code.md §9.2: errors are values; §9.3 lists arity as catchable).
// The guard sits at the chain head, so it covers a product's registered
// effect points (store-open, http-listen, …) as well as code's own. A name
// absent here either checks its own count or reads no argument blindly.
__global g_effect_point_min_arity voidptr

// effect_point_min_arity is built on first use and published once (cx-core-code#63): a const map is
// built before main by every program, a built executable's start-up included (cx-private#2068).
fn effect_point_min_arity() map[string]int {
	p := C.atomic_load_ptr(unsafe { voidptr(&g_effect_point_min_arity) })
	if p != unsafe { nil } {
		return unsafe { *(&map[string]int(voidptr(p))) }
	}
	m := &map[string]int{}
	unsafe {
		*m = effect_point_min_arity_build()
	}
	C.atomic_store_ptr(unsafe { voidptr(&g_effect_point_min_arity) }, voidptr(m))
	return *m
}

fn effect_point_min_arity_build() map[string]int {
	return {
		'i18n-load-catalog':  1
		'store-open':         1
		'store-open-opts':    1
		'crypto-jwks-fetch':  1
		'http-get':           1
		'http-post':          1
		'http-put':           1
		'http-del':           1
		'http-patch':         1
		'http-head':          1
		'http-options':       1
		'http-request':       2
		'http-send':          2
		'http-sse-connect':   1
		'http-sse-events':    1
		'http-ws-connect':    1
		'http-ws-send':       2
		'http-ws-messages':   1
		'http-ws-ping':       1
		'http-ws-close':      1
		'http-ws-accept':     1
		'http-listen':        1
		'http-respond':       2
		'env-var':            1
		'env-has-var':        1
		'env-keychain-read':  2
		'env-var-required':   1
		'env-var-or-default': 2
		'env-var-int':        2
		'env-var-float':      2
		'env-var-bool':       2
	}
}

// effect_point_prefix_ok: the name starts with a prefix an effect_point_min_arity
// key starts with (i18n-, store-, crypto-, http-, env-).
@[inline]
fn effect_point_prefix_ok(name string) bool {
	if name.len < 4 {
		return false
	}
	return match name[0] {
		`i` { name.starts_with('i18n-') }
		`s` { name.starts_with('store-') }
		`c` { name.starts_with('crypto-') }
		`h` { name.starts_with('http-') }
		`e` { name.starts_with('env-') }
		else { false }
	}
}

// effect_point_arity_refusal answers CXER0100 naming the effect point and
// its arity when the call carries fewer arguments than the arm reads.
fn effect_point_arity_refusal(name string, args []cx.Node) ?cx.Node {
	// cx-private#1836: every effect point's name starts with one of five
	// prefixes (effect_point_prefix_ok; the census test holds the table to
	// it), so any other name — a sql-, json- or strings call — skips the
	// table's hash lookup on every stdlib call
	if !effect_point_prefix_ok(name) {
		return none
	}
	want := effect_point_min_arity()[name] or { return none }
	if args.len >= want {
		return none
	}
	return mk_err('cx-err:CXER0100',
		'\$${name}: expected at least ${want} argument(s), got ${args.len} (code.md §9.3)')
}
