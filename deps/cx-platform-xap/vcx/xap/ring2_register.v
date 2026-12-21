module xap

import cxdb
import cxnet
import fabric
import identity
import mail
import store
import xsp
import code {
	ring2_pack_end,
	ring2_pack_line,
	ring2_registry_seal,
}

// ring2_register.v — the COMPOSER of the I3 dispatch seam (#651/#516; see
// ring_registry.v for the design and the ordering argument).
//
// Until RS-18 this one file named every platform family's `$verb`s — the
// impure-verb tables, the env-free and env-aware dispatchers, the
// subscription ops, the iterator walkers, the resets and the §2.1 capability
// mirror — for sql, redis, store, session, fabric, xap and thirteen others.
// `registry/repos.cxd` allocates this path to **cx-platform-xap**, so every
// other platform repository's registration lived in a repository it does not
// own: `extract-db/REPORT.md`'s flag F-D1 measured what that costs —
// `cx-platform-db` shipped four driver bodies that nothing could reach,
// because `[$sql-open]` could not resolve from db's own repository.
//
// RS-18 (owner D20a on #1591; ledger/rulings_2026_09_22_repo_split_followups.md)
// splits registration PER FAMILY. Each family's registration now lives in
// `vcx/platform/<its dispatcher's basename>_register.v`, which `repos.cxd`'s
// first-match rule sends to the same repository as the dispatcher it
// registers. This file composes them and seals the registry, and holds no
// family's names at all.
//
// ORDER IS PRESERVED EXACTLY, and that is why there are two phases. The
// registry keeps four ORDERED lists, and no single family order preserves
// them all at once: the env-free chain wants `store` before `smtp`, and the
// MAIN env chain wants `store` after it. So phase 1 runs each family's
// env-free registrar in the pre-split env-free chain order — which also
// reproduces the shared-env chain's order (http, journal, fabric, xap) and
// the reset list's (session, authz-store) as subsequences — and phase 2 runs the
// main-env registrars in the pre-split main-env order. Every list therefore
// ends up byte-identical to what ring2_register.v produced before the split.
// The unordered registries (the impure name map, the directive map, the
// subscription-ops map, the walker maps and the single-slot hooks) are
// order-free by construction.
//
// What this file still is, and what it is not: it NAMES every family. V
// permits one `init()` per module, so a family cannot install its own
// registrar without something calling it, and a family compiled out of the
// binary would leave the call below dangling. RS-18's "not decided here"
// paragraph states the three mechanisms that would remove the list and their
// costs; until one is ruled, a missing product is a link error in `cx` and
// never a silently unreachable verb — which is the failure mode F-D1 found.
// D33b (owner, 2026-09-23) has since ruled the mechanism: the composer becomes
// GENERATED from registry/modules.cxd behind a drift gate, built with the first
// V product's extraction; until then it is this written list.
//
// RS-24 (owner D28a, D32a): vcx/platform splits into one V module per V
// product, and a split product's register files moved UNCHANGED with their
// dispatchers into its own directory (vcx/cxnet/, vcx/mail/, vcx/cxdb/). This
// file imports each split product and calls its registrars module-qualified,
// in the same two-phase order. Since xap's split this file is xap's own
// (vcx/xap/, module xap, D31a/D32a), and a family still in the residue
// vcx/platform/ is imported from `platform` BY NAME — the import block above
// names, per registrar, the sibling split that turns it into its product's
// import — so its call below reads bare, as before. The one call RS-24 added is mail.iter_walks_mail_ring2_register:
// the smtp/imap walkers left net's walker file (net may not call mail, D34a),
// and the walker registry is order-free.

// ring2_register_all wires every platform pack dispatcher. Called once from
// xap's init() (module_init.v) before any evaluation. In the link kit
// (-d cx_kit, cx-private#2008) it calls cx_closure_fill instead: the kit's own
// weak fill (ring2_closure_fill_every below) registers every pack, and an
// executable `cx build` links from the kit carries a strong fill that calls
// only the lines of the packs its program needs, in this order, so the
// linker drops every product the program never reaches.
fn ring2_register_all() {
	$if cx_kit ? {
		C.cx_closure_fill()
	} $else {
		ring2_register_every()
	}
}

fn C.cx_closure_fill()

// ring2_closure_fill_every is the kit's own fill: every pack, as the CLI has.
@[export: 'cx_closure_fill']
@[weak]
fn ring2_closure_fill_every() {
	ring2_register_every()
}

// ring2_register_every registers every line, in the order the env-free chain
// had before the split (phase 1, then phase 2's main env chain). Each line is
// its own exported function, named with its pack, so a fill can call any
// subset in this order (code.ring2_pack_line records name and pack).
fn ring2_register_every() {
	ring2_line_01()
	ring2_line_02()
	ring2_line_03()
	ring2_line_04()
	ring2_line_05()
	ring2_line_06()
	ring2_line_07()
	ring2_line_08()
	ring2_line_09()
	ring2_line_10()
	ring2_line_11()
	ring2_line_12()
	ring2_line_13()
	ring2_line_14()
	ring2_line_15()
	ring2_line_16()
	ring2_line_17()
	ring2_line_18()
	ring2_line_19()
	ring2_line_20()
	ring2_line_21()
	ring2_line_22()
	ring2_line_23()
	ring2_line_24()
	ring2_line_25()
	ring2_line_26()
	ring2_line_27()
	ring2_line_28()
	$if cx_kit ? {
		// the kit's own cx is the whole CLI: the product hooks the products'
		// init() leave to the fill in the kit (store's CLI verbs, mail's families,
		// db's par hook) are this fill's too
		ring2_kit_cli_extras()
	}
	ring2_seal()
}

@[export: 'cx_ring2_line_01']
fn ring2_line_01() {
	ring2_pack_line('store', 'cx_ring2_line_01')
	store.store_ring2_register() // cx-platform-store
}

@[export: 'cx_ring2_line_02']
fn ring2_line_02() {
	ring2_pack_line('cxdb', 'cx_ring2_line_02')
	cxdb.sql_ring2_register() // cx-platform-db (+ the $if cx_db_redis arm)
}

@[export: 'cx_ring2_line_03']
fn ring2_line_03() {
	ring2_pack_line('cxnet', 'cx_ring2_line_03')
	cxnet.net_ring2_register() // cx-platform-net
}

@[export: 'cx_ring2_line_04']
fn ring2_line_04() {
	ring2_pack_line('cxnet', 'cx_ring2_line_04')
	cxnet.http_serve_ring2_register() // cx-platform-net
}

@[export: 'cx_ring2_line_05']
fn ring2_line_05() {
	ring2_pack_line('mail', 'cx_ring2_line_05')
	mail.smtp_wire_ring2_register() // cx-platform-mail
}

@[export: 'cx_ring2_line_06']
fn ring2_line_06() {
	ring2_pack_line('mail', 'cx_ring2_line_06')
	mail.imap_wire_ring2_register() // cx-platform-mail
}

@[export: 'cx_ring2_line_07']
fn ring2_line_07() {
	ring2_pack_line('store', 'cx_ring2_line_07')
	store.journal_ring2_register() // cx-platform-store
}

@[export: 'cx_ring2_line_08']
fn ring2_line_08() {
	ring2_pack_line('store', 'cx_ring2_line_08')
	store.audit_ring2_register() // cx-platform-store
}

@[export: 'cx_ring2_line_09']
fn ring2_line_09() {
	ring2_pack_line('fabric', 'cx_ring2_line_09')
	fabric.fabric_ring2_register() // cx-platform-fabric
}

@[export: 'cx_ring2_line_10']
fn ring2_line_10() {
	ring2_pack_line('identity', 'cx_ring2_line_10')
	identity.session_ring2_register() // cx-platform-identity
}

@[export: 'cx_ring2_line_11']
fn ring2_line_11() {
	ring2_pack_line('identity', 'cx_ring2_line_11')
	identity.authz_store_ring2_register() // cx-platform-identity (RS-13's journaled half)
}

@[export: 'cx_ring2_line_12']
fn ring2_line_12() {
	ring2_pack_line('identity', 'cx_ring2_line_12')
	identity.did_web_ring2_register() // cx-platform-identity (RS-14)
}

@[export: 'cx_ring2_line_13']
fn ring2_line_13() {
	ring2_pack_line('identity', 'cx_ring2_line_13')
	identity.vc_revocation_ring2_register() // cx-platform-identity (RS-14)
}

@[export: 'cx_ring2_line_14']
fn ring2_line_14() {
	ring2_pack_line('xap', 'cx_ring2_line_14')
	xap_ring2_register() // cx-platform-xap (the host + the dist half)
}

@[export: 'cx_ring2_line_15']
fn ring2_line_15() {
	ring2_pack_line('xsp', 'cx_ring2_line_15')
	xsp.xsp_auth_ring2_register() // cx-platform-xsp (RULED: D65d)
}

@[export: 'cx_ring2_line_16']
fn ring2_line_16() {
	ring2_pack_line('store', 'cx_ring2_line_16')
	store.store_ft_ring2_register() // cx-platform-store
}

@[export: 'cx_ring2_line_17']
fn ring2_line_17() {
	ring2_pack_line('store', 'cx_ring2_line_17')
	store.live_ring2_register() // cx-platform-store
}

@[export: 'cx_ring2_line_18']
fn ring2_line_18() {
	ring2_pack_line('cxnet', 'cx_ring2_line_18')
	cxnet.services_ring2_register() // cx-platform-net
}

@[export: 'cx_ring2_line_19']
fn ring2_line_19() {
	ring2_pack_line('cxnet', 'cx_ring2_line_19')
	cxnet.iter_walks_ring2_register() // cx-platform-net
}

@[export: 'cx_ring2_line_20']
fn ring2_line_20() {
	ring2_pack_line('mail', 'cx_ring2_line_20')
	mail.iter_walks_mail_ring2_register() // cx-platform-mail (RS-24: the smtp/imap walkers left net)
}

@[export: 'cx_ring2_line_21']
fn ring2_line_21() {
	ring2_pack_line('xap', 'cx_ring2_line_21')
	flow_ring2_register() // cx-platform-xap (F-F2: flow's body is here)
}

@[export: 'cx_ring2_line_22']
fn ring2_line_22() {
	ring2_pack_line('identity', 'cx_ring2_line_22')
	identity.authz_store_ring2_register_env_main()
}

@[export: 'cx_ring2_line_23']
fn ring2_line_23() {
	ring2_pack_line('xap', 'cx_ring2_line_23')
	flow_ring2_register_env_main()
}

@[export: 'cx_ring2_line_24']
fn ring2_line_24() {
	ring2_pack_line('mail', 'cx_ring2_line_24')
	mail.smtp_wire_ring2_register_env_main()
}

@[export: 'cx_ring2_line_25']
fn ring2_line_25() {
	ring2_pack_line('mail', 'cx_ring2_line_25')
	mail.imap_wire_ring2_register_env_main()
}

@[export: 'cx_ring2_line_26']
fn ring2_line_26() {
	ring2_pack_line('cxnet', 'cx_ring2_line_26')
	cxnet.serve_file_ring2_register_env_main()
}

@[export: 'cx_ring2_line_27']
fn ring2_line_27() {
	ring2_pack_line('store', 'cx_ring2_line_27')
	store.store_ring2_register_env_main()
}

@[export: 'cx_ring2_line_28']
fn ring2_line_28() {
	ring2_pack_line('store', 'cx_ring2_line_28')
	store.live_ring2_register_env_main()
}

// ring2_kit_cli_extras: what store's and fabric's init() register outside the
// kit — their CLI verbs (store-serve, fabric-serve, …), which a program's
// executable never runs.
fn ring2_kit_cli_extras() {
	$if cx_platform ? {
		store.cli_verbs_register()
		fabric.cli_verbs_register()
	}
}

@[export: 'cx_ring2_seal']
fn ring2_seal() {
	ring2_pack_end()
	ring2_registry_seal()
}

// ── the platform half of the §2.1 effect-point mirror (#827) ───────────
//
// RULED tables-1a: security.md §2.1 is the normative closed effect-point
// table and the implementation is its MIRROR — a row lands in the spec
// first, and a gate asserts equality in both directions.
//
// Ring 1's half of that mirror is `code.capability_gated_prims()`. It
// cannot carry these: the gated socket surface lives above the rings, and
// Ring 1 may not import it (cx_partition.md §3). Bending the import
// contract to make the gate convenient is not on the table, so this module
// exposes its own half here and the GATE unions the two — legitimate,
// because tests and tooling may import anything (§3).
//
// RS-18: the ROWS are each family's, beside the guard sites that charge
// them — this function only unions what the compiled-in families contribute,
// so a family that is not in the artifact contributes no row rather than
// leaving one behind. db's two gated opens are a FLAG rather than rows and
// the reasoning moved with them, to sql_register.v.
pub fn platform_capability_gated_prims() map[string]string {
	mut t := map[string]string{}
	for k, v in cxnet.net_capability_gated_prims() {
		t[k] = v
	}
	for k, v in cxnet.http_serve_capability_gated_prims() {
		t[k] = v
	}
	for k, v in mail.smtp_wire_capability_gated_prims() {
		t[k] = v
	}
	for k, v in mail.imap_wire_capability_gated_prims() {
		t[k] = v
	}
	return t
}
