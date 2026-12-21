module store

import code { cap_guard, mk_err }
import cx
import encoding.hex
import os
import sync

// store_serve_local.v — the corpus-lane store-wire fixture (cx-private#1939,
// BAR-1939 = (a)): a program serves one of its own open stores over THE store
// wire (the XSP store profile) from inside its process, with principals it
// names bound to visibility classes, and opens client handles AS those
// principals. A corpus case can then read a class-bound corpus through a real
// cx-store+xsp:// session — attach, XSP-AUTH, the grant's class binding and
// the verb dispatch the daemon runs — with no daemon process and no secret in
// the case text.
//
//   [$store:serve-local $store [map <name>="<class>" …]]  -> the store URL
//   [$store:principal-opts $url "<name>"]                 -> that principal's
//       client open-opts [map xsp-did=… xsp-seed-env=…], for $store:open-opts
//       and $journal:open
//
// Each named principal is a freshly minted Ed25519 identity (the mint behind
// `cx store-mint-principal`); its grant names caps read+write and, when the
// class is non-empty, vis=<class> (empty = unbound: the bottom class). A class
// the store's lattice does not declare, or any class on a store with no
// lattice, refuses CXER1148 exactly as the daemon's config load does. The
// seeds live in this process's environment under names only the store's open reads;
// they never appear in a value the program sees (principal-opts names the
// variable, never its content). The listener binds
// 127.0.0.1 on a free port of the band 27700-27899 and serves until the
// process exits. Serving needs the `net` grant.

struct ServeLocalPrincipal {
	did      string
	seed_env string
}

struct ServeLocalReg {
mut:
	by_url map[string]map[string]ServeLocalPrincipal
}

// the fixture's principals, by served URL (one process-wide table)
const g_serve_local = &ServeLocalReg{}
const g_serve_local_lock = &sync.Mutex(sync.new_mutex())

fn serve_local_reg() &ServeLocalReg {
	return unsafe { g_serve_local }
}

const serve_local_port_lo = 27700
const serve_local_port_n = 200

fn store_serve_local(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER0108', 'E_ARG: serve-local expects ($store $principals)')
	}
	if d := cap_guard('net', 'store serve-local') {
		return d
	}
	ms := store_for_guard(args[0]) or {
		return mk_err('cx-err:CXER0108', 'E_ARG: serve-local serves an open local store handle')
	}
	// the principals: name -> class ('' = unbound)
	mut names := []string{}
	mut classes := map[string]string{}
	for e in args[1].map_entries() {
		if e.is_decl() {
			continue
		}
		names << e.key_str()
		classes[e.key_str()] = match e.value.kind() {
			.scalar_node { cx.scalar_value_str_public(e.value.scalar_value()) }
			.text_node { e.value.text_node().value }
			else { '' }
		}
	}
	if args[1].is_element() {
		for a in args[1].element().attrs {
			names << a.name
			classes[a.name] = cx.scalar_value_str_public(a.value)
		}
	}
	if names.len == 0 {
		return mk_err('cx-err:CXER0108', 'E_ARG: serve-local names no principal')
	}
	for n in names {
		if n == '' || !n.bytes().all(it.is_alnum() || it == `-`) {
			return mk_err('cx-err:CXER0108', 'E_ARG: serve-local principal name "${n}" must be a [A-Za-z0-9-] word')
		}
		cls := classes[n] or { '' }
		if cls == '' {
			continue
		}
		if !ms.vis_on {
			return mk_err(vis_err_class, 'E_STORE_VIS_CLASS_UNKNOWN: principal "${n}" is bound to class `${cls}`, but this store declares no visibility lattice (store.md §6.7)')
		}
		vis_class_of(&ms.vis, cls) or {
			return mk_err(vis_err_class, 'E_STORE_VIS_CLASS_UNKNOWN: principal "${n}" is bound to class `${cls}`, which the lattice `${ms.vis.decl}` does not declare (store.md §6.7)')
		}
	}
	host := svc_mint_xsp_principal() or {
		return mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: serve-local: ${err.msg()}')
	}
	mut listener := cx.mk_scalar_node(cx.ScalarNode{})
	mut port := 0
	salt := int((u64(os.getpid()) * u64(2654435761)) % u64(serve_local_port_n))
	for i in 0 .. serve_local_port_n {
		p := serve_local_port_lo + (salt + i) % serve_local_port_n
		l := svc_listen('tcp://127.0.0.1:${p}')
		if !svc_is_err(l) {
			listener = l
			port = p
			break
		}
	}
	if port == 0 {
		return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: serve-local found no free port in ${serve_local_port_lo}-${serve_local_port_lo +
			serve_local_port_n - 1}')
	}
	url := 'cx-store+xsp://127.0.0.1:${port}/main/'
	mut grants := []XspGrant{}
	mut table := map[string]ServeLocalPrincipal{}
	for n in names {
		p := svc_mint_xsp_principal() or {
			return mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: serve-local: ${err.msg()}')
		}
		env := 'CX_STORE_SERVE_LOCAL_${port}_${n.to_upper().replace('-', '_')}'
		os.setenv(env, p.seed_hex, true)
		table[n] = ServeLocalPrincipal{
			did:      p.did
			seed_env: env
		}
		grants << XspGrant{
			did:  p.did
			caps: ['read', 'write']
			vis:  classes[n] or { '' }
		}
	}
	cfg := XspConfig{
		enabled:       true
		addr:          '127.0.0.1:${port}'
		identity_did:  host.did
		identity_seed: hex.decode(host.seed_hex) or { []u8{} }
		mutual:        true
		grants:        grants
	}
	ctx := ServeContext{
		mounts:   {
			'main': args[0]
		}
		xsp_addr: cfg.addr
		xsp_did:  host.did
		xsp_cfg:  cfg
	}
	g_serve_local_lock.lock()
	mut reg := serve_local_reg()
	reg.by_url[url] = table.clone()
	g_serve_local_lock.unlock()
	spawn run_store_xsp_serve_loop(listener, cfg, ctx, serve_local_never_stop)
	return store_str(url)
}

fn serve_local_never_stop() bool {
	return false
}

// store_principal_opts answers the client open-opts of a principal
// serve-local minted for `url` in this process: [map xsp-did=<its did>
// xsp-seed-env=<the variable holding its seed>] — the open-opts identity path,
// unchanged. A name serve-local did not mint refuses CXER1131.
fn store_principal_opts(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER0108', 'E_ARG: principal-opts expects ($url $principal)')
	}
	url := store_arg_str(args[0]) or {
		return mk_err('cx-err:CXER0108', 'E_ARG: principal-opts: $url must be a string')
	}
	name := store_arg_str(args[1]) or {
		return mk_err('cx-err:CXER0108', 'E_ARG: principal-opts: $principal must be a string')
	}
	g_serve_local_lock.lock()
	reg := serve_local_reg()
	mut found := false
	mut p := ServeLocalPrincipal{}
	if url in reg.by_url {
		if q := reg.by_url[url][name] {
			p = q
			found = true
		}
	}
	g_serve_local_lock.unlock()
	if !found {
		return mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: principal-opts: "${name}" is no principal serve-local minted for ${url} in this process')
	}
	return cx.mk_element(cx.Element{
		name:  'map'
		attrs: [cx.Attribute{
			name:  'xsp-did'
			value: cx.sv_of(p.did)
		}, cx.Attribute{
			name:  'xsp-seed-env'
			value: cx.sv_of(p.seed_env)
		}]
	})
}
