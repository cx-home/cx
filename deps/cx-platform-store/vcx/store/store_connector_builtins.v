@[has_globals]
module store

import code {
	mk_err,
	cap_guard,
}
import cx
import sync

// store_connector_builtins.v — the ADMISSION half of what was
// `cx-platform/connector`'s native code, moved DOWN into store as named
// builtins so the kit above is pure CX (RULED: RS-6; #1589's
// cx-platform-connector row, #1591 item 9).
//
// WHAT MOVED AND WHY THIS MODULE. A module lives with its highest verb. The two
// builtins here are the two checks a call must pass BEFORE it is taken, and
// they are one subject:
//
//   • the SPEND LEDGER (`store-spend-record` / `-window` / `-release`) is
//     RS-6's third thing verbatim. Its highest verb is a LEDGER verb — append
//     an instant to a bounded window, read a window back — which is the verb
//     this repository already gives store: the journal, the live stream and the
//     audit stream are all streams ON the store. It decides nothing: the budget
//     arithmetic over a window is the caller's, pure, and unchanged.
//   • the CAP GUARD (`store-cap-guard`) is RS-6's fourth thing. By its own verb
//     it is neither identity's nor store's: it is Ring 1's `cap_guard` asked at
//     an effect point, and it holds no state. It lands HERE, beside the ledger,
//     because the two are one gate read twice — "may this process take this
//     effect" and "may this caller afford it" — and admission answered by one
//     module is a seam a reader can follow. RESULTS.md carries the alternative
//     and what it would cost.
//
// The credential binding, the token store and the secret handle are NOT here:
// their highest verb is a credential verb and they are in
// `identity_connector_builtins.v`.
//
// The binding id this file is keyed by is OPAQUE: this module mints none and
// looks none up, so the ledger holds no reference into identity's registry and
// the two can be pulled apart into two repositories without a shared struct.

// StoreSpendLedger — the process's recorded spend. ONE flat map keyed
// `id \x1f gateway \x1f tenant`, not a map of maps: V refuses to copy a map by
// value, and a nested one would have to be moved or cloned on every append.
// The id is the first segment so releasing a binding is a prefix sweep.
struct StoreSpendLedger {
mut:
	windows map[string][]string
}

__global (
	g_store_spend_ledger voidptr
)

const g_store_spend_lock = &sync.Mutex(sync.new_mutex())

// st_err_binding is the arity refusal these builtins answer when a caller
// passes too few arguments. It keeps CXER6320 verbatim: no CX caller can reach
// it, and re-coding it would move a registered code for a path nothing takes.
const st_err_binding = 'cx-err:CXER6320'

// st_spend_window_cap bounds one window. Far above any `max=` a window can
// carry, so the bound never changes an answer, and it keeps a long-lived
// deployment's memory flat.
const st_spend_window_cap = 4096

fn store_spend_ledger() &StoreSpendLedger {
	if g_store_spend_ledger == unsafe { nil } {
		l := &StoreSpendLedger{}
		g_store_spend_ledger = voidptr(l)
	}
	return unsafe { &StoreSpendLedger(g_store_spend_ledger) }
}

fn st_arg_str(n cx.Node) string {
	if n.is_string() {
		return n.string_value()
	}
	if n.is_int() {
		return n.int_value().str()
	}
	if n.is_element() {
		el := n.element()
		if el.items.len == 1 {
			return st_arg_str(el.items[0])
		}
	}
	return ''
}

fn st_arg_int(n cx.Node) int {
	if n.is_int() {
		return int(n.int_value())
	}
	return st_arg_str(n).int()
}

fn st_binding_prefix(id int) string {
	return '${id}\x1f'
}

fn st_window_key(id int, gateway string, tenant string) string {
	return '${id}\x1f${gateway}\x1f${tenant}'
}

// ── the capability check at the effect point ──────────────────────────────

// store_cap_guard is the check taken BEFORE anything is planned, built or
// dialed, and BEFORE pack availability — so a build without a pack still
// answers `CXER0271` first and "may I reach the network" never varies with
// which packs a build included. It answers the CXER0271 err VALUE when the
// capability is not granted and `null` when the effect may proceed; a caller
// returns the err unchanged, so a denial reaches its caller as the bare code
// the corpus pins and never as a wrapped one.
//
// The RESOURCE is the caller's own string, passed verbatim: the kit above
// spells its own `connector:<resource>` prefix, so this module hard-codes no
// caller's vocabulary.
fn store_cap_guard(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(st_err_binding,
			'E_CONNECTOR_BINDING: cap-guard expects (capability, resource)')
	}
	capability := st_arg_str(args[0])
	resource := if args.len > 1 { st_arg_str(args[1]) } else { '' }
	if d := cap_guard(capability, resource) {
		return d
	}
	return cx.mk_null()
}

// ── the spend ledger ──────────────────────────────────────────────────────

// store_spend_window answers `[ledger [at …]…]` for one window — the vendor's
// when `tenant` is empty, that tenant's otherwise. Two limits, never conflated;
// the arithmetic is the same for both and only the window differs.
fn store_spend_window(args []cx.Node) cx.Node {
	if args.len < 2 {
		return cx.mk_element(cx.Element{ name: 'ledger' })
	}
	mut l := unsafe { g_store_spend_lock }
	l.@lock()
	defer { l.unlock() }
	led := store_spend_ledger()
	id := st_arg_int(args[0])
	tenant := if args.len > 2 { st_arg_str(args[2]) } else { '' }
	key := st_window_key(id, st_arg_str(args[1]), tenant)
	mut items := []cx.Node{}
	if spends := led.windows[key] {
		for at in spends {
			items << cx.mk_element(cx.Element{
				name:  'at'
				items: [cx.mk_string(at)]
			})
		}
	}
	return cx.mk_element(cx.Element{
		name:  'ledger'
		items: items
	})
}

// store_spend_record records one call against BOTH windows — the vendor's and
// the tenant's — because a call must pass both.
fn store_spend_record(args []cx.Node) cx.Node {
	if args.len < 4 {
		return cx.mk_null()
	}
	mut l := unsafe { g_store_spend_lock }
	l.@lock()
	defer { l.unlock() }
	mut led := store_spend_ledger()
	id := st_arg_int(args[0])
	gateway := st_arg_str(args[1])
	tenant := st_arg_str(args[2])
	at := st_arg_str(args[3])
	for key in [st_window_key(id, gateway, ''), st_window_key(id, gateway, tenant)] {
		mut spends := led.windows[key] or { []string{} }
		spends << at
		if spends.len > st_spend_window_cap {
			spends = spends[spends.len - st_spend_window_cap..].clone()
		}
		led.windows[key] = spends
	}
	return cx.mk_null()
}

// store_spend_release drops every window of one binding and no other. It is
// what a caller reaches when it closes a binding, and releasing a binding that
// holds nothing is `null` and never an error.
fn store_spend_release(args []cx.Node) cx.Node {
	if args.len < 1 {
		return cx.mk_null()
	}
	mut l := unsafe { g_store_spend_lock }
	l.@lock()
	defer { l.unlock() }
	mut led := store_spend_ledger()
	prefix := st_binding_prefix(st_arg_int(args[0]))
	mut doomed := []string{}
	for key, _ in led.windows {
		if key.starts_with(prefix) {
			doomed << key
		}
	}
	for key in doomed {
		led.windows.delete(key)
	}
	return cx.mk_null()
}

// ── dispatch ──────────────────────────────────────────────────────────────

fn store_connector_ring2_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'store-cap-guard' {
			return store_cap_guard(args)
		}
		'store-spend-record' {
			return store_spend_record(args)
		}
		'store-spend-window' {
			return store_spend_window(args)
		}
		'store-spend-release' {
			return store_spend_release(args)
		}
		else {
			return none
		}
	}

	return none
}
