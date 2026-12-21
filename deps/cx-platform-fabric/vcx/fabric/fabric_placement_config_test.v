module fabric

import os

// fabric.md §10.1 (DRAFT, cx-platform-fabric#5): the placement mount's
// configuration — placement=true needs a cx-store+xsp:// store and the
// mount's client identity; voters= rides placement=true only; a config with
// a placement mount refuses [retention] (retention rotates a mount's store,
// which a placement mount does not own).

fn fpc_cfg(mount string, extra string) string {
	// RFC 8032 TEST 2's seed derives the identity's did
	os.setenv('CX_FPC_SEED', '4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb', true)
	return '[fabric-service
  [bind addr="127.0.0.1:1"]
  [identity did="did:key:z6MkiaMbhXHNA4eJVCCj8dbzKzTgYDKf6crKgHVHid1F1WCT" seed-env="CX_FPC_SEED"]
  [fabrics ${mount}]${extra}]'
}

fn fpc_refused(src string, needle string) {
	parse_fabric_service_config(src) or {
		assert err.msg().contains('CXER4929') && err.msg().contains(needle), err.msg()
		return
	}
	assert false, 'admitted: ${src}'
}

fn test_a_placement_mount_parses_with_its_store_identity_and_voters() {
	cfg := parse_fabric_service_config(fpc_cfg('[fabric name="m" store="cx-store+xsp://127.0.0.1:2/m" tenant="t" placement=true voters="xsp://127.0.0.1:2 xsp://127.0.0.1:4" xsp-did="did:key:z6Mk" xsp-seed-env="S"]',
		'')) or { panic(err) }
	assert cfg.mounts.len == 1
	assert cfg.mounts[0].placement
	assert cfg.mounts[0].voters == 'xsp://127.0.0.1:2 xsp://127.0.0.1:4'
	plain := parse_fabric_service_config(fpc_cfg('[fabric name="m" store="mem://x" tenant="t"]',
		'')) or { panic(err) }
	assert !plain.mounts[0].placement
}

fn test_a_placement_mount_needs_a_served_store_and_its_identity() {
	fpc_refused(fpc_cfg('[fabric name="m" store="mem://x" tenant="t" placement=true]', ''),
		'cx-store+xsp://')
	fpc_refused(fpc_cfg('[fabric name="m" store="cx-store+xsp://127.0.0.1:2/m" tenant="t" placement=true]',
		''), 'xsp-did=')
	fpc_refused(fpc_cfg('[fabric name="m" store="cx-store+xsp://127.0.0.1:2/m" tenant="t" placement=yes xsp-did="d" xsp-seed-env="S"]',
		''), 'placement= is true or false')
	fpc_refused(fpc_cfg('[fabric name="m" store="mem://x" tenant="t" voters="xsp://127.0.0.1:2"]',
		''), 'voters= rides placement=true only')
}

fn test_retention_refuses_beside_a_placement_mount() {
	fpc_refused(fpc_cfg('[fabric name="m" store="cx-store+xsp://127.0.0.1:2/m" tenant="t" placement=true xsp-did="d" xsp-seed-env="S"]',
		'\n  [retention [stream name="*" hot=10 archive="none"]]'), '[retention] cannot ride')
}

// §10.1: a rotate request on a placement mount refuses E_FABRIC_ROTATE_BLOCKED
// with reason=placement (the store's groups own its streams); the same request
// on a mount that is not placed is not refused for that reason
fn test_rotate_refuses_on_a_placement_mount() {
	who := 'did:key:z6MkiaMbhXHNA4eJVCCj8dbzKzTgYDKf6crKgHVHid1F1WCT'
	cfg := parse_fabric_service_config(fpc_cfg('[fabric name="m" store="cx-store+xsp://127.0.0.1:2/m" tenant="t" placement=true xsp-did="d" xsp-seed-env="S"]',
		'\n  [principals [principal did="${who}" [grant action="rotate" scope="*"]]]')) or {
		panic(err)
	}
	mut srv := FabricServer{
		cfg: cfg
	}
	srv.mounts['t'] = &FsMount{
		name:      'm'
		tenant:    't'
		store_url: 'cx-store+xsp://127.0.0.1:2/m'
		placed:    true
	}
	r := fs_rotate_refusal(&srv, who, 't', 2) or {
		assert false, 'a rotate on a placement mount was admitted'
		return
	}
	assert r.is_element()
	code := r.element().attr('code')
	msg := r.element().attr('message')
	assert code.contains('CXER4936') && msg.contains('reason=placement'), '${code} ${msg}'
	srv.mounts['t'] = &FsMount{
		name:      'm'
		tenant:    't'
		store_url: 'file:///tmp/cx_fpc_rotate/m'
		placed:    false
	}
	if r2 := fs_rotate_refusal(&srv, who, 't', 2) {
		assert !r2.element().attr('message').contains('reason=placement'), r2.element().attr('message')
	}
}

// fabric.md §10.1, one process a node (cx-platform-fabric#5 peak memory):
// [store config="<path>"] names the store daemon's config that fabric-serve
// runs inside its own process; config= is required; no [store] = none.
fn test_a_store_section_names_the_store_daemon_this_node_hosts() {
	m := '[fabric name="m" store="cx-store+xsp://127.0.0.1:2/m" tenant="t" placement=true xsp-did="did:key:z6Mk" xsp-seed-env="S"]'
	cfg := parse_fabric_service_config(fpc_cfg(m, '\n  [store config="/n1/serve.cx"]')) or { panic(err) }
	assert cfg.store_config == '/n1/serve.cx'
	none_ := parse_fabric_service_config(fpc_cfg(m, '')) or { panic(err) }
	assert none_.store_config == ''
	fpc_refused(fpc_cfg(m, '\n  [store]'), '[store] requires config=')
	fpc_refused(fpc_cfg(m, '\n  [store config="/x" dir="/y"]'), 'unknown attribute `dir` in [store]')
}
