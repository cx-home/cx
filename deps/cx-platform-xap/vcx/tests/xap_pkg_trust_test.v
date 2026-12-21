// xap_pkg_trust_test.v — what a `pkg:` load trusts (cx-platform-xap#33,
// DESIGN-33 https://github.com/cx-home/cx-platform-xap/issues/33#issuecomment-7465052758).
//
// The xap-dist corpus grades the verify chain case by case
// (conformance/xap/xap-dist.cxd, xap-dist-33-*). What a .cxd case cannot
// reach is the module loader: a registry bound through CX_REGISTRY and a
// `[?lib 'pkg:…']` load run by the real binary. Two loads, each pinned by
// manifest hash (the hash is the publisher anchor, DESIGN-33 §2), so the only
// thing under test is what the loader checks:
//
//   1. a manifest changed after signing (its exports list grew, the genuine
//      signature copied over) refuses CXER4882 — the signature covers the
//      whole manifest (§1). Red before: the load ran, rc 0.
//   2. a package whose required package fails its own verify refuses with the
//      dependency's code, CXER4882, naming it — the loader walks `requires`
//      through the one verified-manifest function (§3). Red before: the
//      loader never read `requires`; the load ran, rc 0.
//
// Black-box: cx programs run by testenv's cx against a file:// registry. No
// socket.

module main

import os
import testenv

fn xt_write(dir string, name string, content string) string {
	p := os.join_path(dir, name)
	os.write_file(p, content) or { panic('write ${p}: ${err}') }
	return p
}

fn xt_tmp(tag string) (string, string) {
	tmp := os.join_path(os.temp_dir(), 'cx-xap33-${tag}-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	reg := os.join_path(tmp, 'registry')
	os.mkdir_all(reg) or { panic('mkdir ${reg}: ${err}') }
	return tmp, reg
}

// xt_publish runs a publish program and returns the manifest hash it prints.
fn xt_publish(cxbin string, prog string) string {
	r := os.execute('${cxbin} --allow-read --allow-write --allow-random ${prog}')
	assert r.exit_code == 0, 'publish failed (${r.exit_code}): ${r.output}'
	return r.output.trim_space().trim("'")
}

// xt_load runs `main` with CX_REGISTRY bound to `reg`.
fn xt_load(cxbin string, reg string, main string) os.Result {
	return os.execute('CX_REGISTRY=file://${reg} ${cxbin} --allow-read ${main}')
}

// shapes@1.0.0: signed, then its exports list changed and the signature copied
// over; prints the hash of the manifest the registry serves.
fn xt_changed_manifest_prog(reg string) string {
	return '[?lib \'cx-platform/xap\' as=xap]
[?lib \'cx-platform/store\' as=store]
[?lib \'cx-stdlib/crypto\' as=crypto]
[?lib \'cx-stdlib/did\' as=did]
[?let [= \$s [\$store:open "file://${reg}"]]
 [= \$kp [\$crypto:ed25519-keypair]]
 [= \$pub [\$did:key-create \$kp@public]]
 [= \$tree [\$xap:pkg-tree ([entry path=\'shapes.cx\' \'[?def area scope=public (\$w \$h) [* \$w \$h]]\'])]]
 [= \$draft [?element "package" [?attr "name" "shapes"] [?attr "version" "1.0.0"] [?attr "kind" "library"]
              [?element "publisher" [?attr "did" \$pub]]
              [?element "exports" [?element "def" [?attr "name" "shapes/area"]]]]]
 [= \$sealed [\$xap:pkg-seal \$s \$tree \$draft]]
 [= \$signed [\$xap:pkg-sign [\$store:get-doc \$s \$sealed@manifest] \$kp@private]]
 [= \$changed [?element "package" [?attr "name" "shapes"] [?attr "version" "1.0.0"] [?attr "kind" "library"]
              [?attr "hash" \$signed@hash]
              [?element "publisher" [?attr "did" \$pub]]
              [?element "exports" [?element "def" [?attr "name" "shapes/area"]] [?element "def" [?attr "name" "shapes/added-after-signing"]]]
              \$signed/signature]]
 [= \$mh [\$store:put-doc \$s \$changed]]
 [= \$done [\$xap:pkg-publish \$s "shapes" "1.0.0" \$mh]]
 \$mh]
'
}

// dep@1.0.0 carries a signature made for another manifest of its publisher
// (pkg-sign refuses a key that is not the publisher's, so a bad dependency is
// one whose signature does not cover it); app@1.0.0, genuinely signed by that
// publisher, requires dep; prints app's manifest hash.
fn xt_bad_requires_prog(reg string) string {
	return '[?lib \'cx-platform/xap\' as=xap]
[?lib \'cx-platform/store\' as=store]
[?lib \'cx-stdlib/crypto\' as=crypto]
[?lib \'cx-stdlib/did\' as=did]
[?let [= \$s [\$store:open "file://${reg}"]]
 [= \$kp [\$crypto:ed25519-keypair]]
 [= \$pub [\$did:key-create \$kp@public]]
 [= \$dt [\$xap:pkg-tree ([entry path=\'dep.cx\' \'[?def one scope=public () 1]\'])]]
 [= \$dd [?element "package" [?attr "name" "dep"] [?attr "version" "1.0.0"] [?attr "kind" "library"]
              [?element "publisher" [?attr "did" \$pub]]
              [?element "exports" [?element "def" [?attr "name" "dep/one"]]]]]
 [= \$ds [\$xap:pkg-seal \$s \$dt \$dd]]
 [= \$dm [\$store:get-doc \$s \$ds@manifest]]
 [= \$decoy [\$xap:pkg-sign [\$store:get-doc \$s [\$xap:pkg-seal \$s [\$xap:pkg-tree ([entry path=\'decoy.cx\' \'[?def z scope=public () 0]\'])] [?element "package" [?attr "name" "decoy"] [?attr "version" "1.0.0"] [?attr "kind" "library"] [?element "publisher" [?attr "did" \$pub]] [?element "exports" [?element "def" [?attr "name" "decoy/z"]]]]]@manifest] \$kp@private]]
 [= \$bad [?element "package" [?attr "name" "dep"] [?attr "version" "1.0.0"] [?attr "kind" "library"] [?attr "hash" \$dm@hash]
              [?element "publisher" [?attr "did" \$pub]]
              [?element "exports" [?element "def" [?attr "name" "dep/one"]]]
              \$decoy/signature]]
 [= \$dp [\$xap:pkg-publish \$s "dep" "1.0.0" [\$store:put-doc \$s \$bad]]]
 [= \$at [\$xap:pkg-tree ([entry path=\'app.cx\' \'[?def two scope=public () 2]\'])]]
 [= \$ad [?element "package" [?attr "name" "app"] [?attr "version" "1.0.0"] [?attr "kind" "library"]
              [?element "publisher" [?attr "did" \$pub]]
              [?element "requires" [?element "require" [?attr "library" "dep"] [?attr "versions" "1.0.0"]]]
              [?element "exports" [?element "def" [?attr "name" "app/two"]]]]]
 [= \$as [\$xap:pkg-seal \$s \$at \$ad]]
 [= \$mh [\$store:put-doc \$s [\$xap:pkg-sign [\$store:get-doc \$s \$as@manifest] \$kp@private]]]
 [= \$ap [\$xap:pkg-publish \$s "app" "1.0.0" \$mh]]
 \$mh]
'
}

fn test_xap33_load_of_a_manifest_changed_after_signing_refuses() {
	cxbin := testenv.cx_bin()
	tmp, reg := xt_tmp('changed')
	defer {
		os.rmdir_all(tmp) or {}
	}
	mh := xt_publish(cxbin, xt_write(tmp, 'publish.cx', xt_changed_manifest_prog(reg)))
	assert mh.starts_with('sha2-256:'), 'publish printed no manifest hash: ${mh}'
	main := xt_write(tmp, 'main.cx', "[?lib 'pkg:shapes@1.0.0#${mh}' as=shapes]\n{area: [\$shapes:area 3 4]}\n")
	r := xt_load(cxbin, reg, main)
	assert r.exit_code != 0, 'a pkg: load of a manifest changed after signing ran (rc 0): ${r.output}'
	assert r.output.contains('CXER4882'), 'the refusal must be the signature code CXER4882: ${r.output}'
}

fn test_xap33_load_of_a_package_whose_required_package_fails_verify_refuses() {
	cxbin := testenv.cx_bin()
	tmp, reg := xt_tmp('requires')
	defer {
		os.rmdir_all(tmp) or {}
	}
	mh := xt_publish(cxbin, xt_write(tmp, 'publish.cx', xt_bad_requires_prog(reg)))
	assert mh.starts_with('sha2-256:'), 'publish printed no manifest hash: ${mh}'
	main := xt_write(tmp, 'main.cx', "[?lib 'pkg:app@1.0.0#${mh}' as=app]\n{two: [\$app:two]}\n")
	r := xt_load(cxbin, reg, main)
	assert r.exit_code != 0, 'a pkg: load of a package whose required package fails verify ran (rc 0): ${r.output}'
	assert r.output.contains('CXER4882') && r.output.contains('dep'), 'the refusal must carry the dependency\'s own code CXER4882 and name it: ${r.output}'
}

// shapes@1.0.0, genuinely signed; prints '<manifest hash> <publisher did>'.
fn xt_genuine_prog(reg string) string {
	return '[?lib \'cx-platform/xap\' as=xap]
[?lib \'cx-platform/store\' as=store]
[?lib \'cx-stdlib/crypto\' as=crypto]
[?lib \'cx-stdlib/did\' as=did]
[?let [= \$s [\$store:open "file://${reg}"]]
 [= \$kp [\$crypto:ed25519-keypair]]
 [= \$pub [\$did:key-create \$kp@public]]
 [= \$tree [\$xap:pkg-tree ([entry path=\'shapes.cx\' \'[?def area scope=public (\$w \$h) [* \$w \$h]]\'])]]
 [= \$draft [?element "package" [?attr "name" "shapes"] [?attr "version" "1.0.0"] [?attr "kind" "library"]
              [?element "publisher" [?attr "did" \$pub]]
              [?element "exports" [?element "def" [?attr "name" "shapes/area"]]]]]
 [= \$sealed [\$xap:pkg-seal \$s \$tree \$draft]]
 [= \$mh [\$store:put-doc \$s [\$xap:pkg-sign [\$store:get-doc \$s \$sealed@manifest] \$kp@private]]]
 [= \$done [\$xap:pkg-publish \$s "shapes" "1.0.0" \$mh]]
 [\$concat \$mh " " \$pub]]
'
}

// The loader's three anchors (DESIGN-33 §2, row 2 cases 6-8): a bare
// `pkg:name@ver` with no CX_PKG_PUBLISHERS refuses CXER4888 naming the
// binding; the `#hash` form loads (the pin is the anchor); the bare form loads
// once CX_PKG_PUBLISHERS names a file accepting the publisher.
fn test_xap33_loader_anchors_a_bare_name_only_through_cx_pkg_publishers() {
	cxbin := testenv.cx_bin()
	tmp, reg := xt_tmp('anchor')
	defer {
		os.rmdir_all(tmp) or {}
	}
	r0 := os.execute('${cxbin} --allow-read --allow-write --allow-random ${xt_write(tmp,
		'publish.cx', xt_genuine_prog(reg))}')
	assert r0.exit_code == 0, 'publish failed (${r0.exit_code}): ${r0.output}'
	parts := r0.output.trim_space().trim("'").split(' ')
	assert parts.len == 2, 'publish printed: ${r0.output}'
	mh, did := parts[0], parts[1]
	bare := xt_write(tmp, 'bare.cx', "[?lib 'pkg:shapes@1.0.0' as=shapes]\n{area: [\$shapes:area 3 4]}\n")
	pinned := xt_write(tmp, 'pinned.cx', "[?lib 'pkg:shapes@1.0.0#${mh}' as=shapes]\n{area: [\$shapes:area 3 4]}\n")
	// 6. bare name, no CX_PKG_PUBLISHERS → CXER4888
	r6 := os.execute('env -u CX_PKG_PUBLISHERS CX_REGISTRY=file://${reg} ${cxbin} --allow-read ${bare}')
	assert r6.exit_code != 0, 'a bare pkg: load with no accepted publisher ran: ${r6.output}'
	assert r6.output.contains('CXER4888') && r6.output.contains('CX_PKG_PUBLISHERS'), 'the refusal must be CXER4888 naming CX_PKG_PUBLISHERS: ${r6.output}'
	// 7. #hash pin → loads
	r7 := os.execute('env -u CX_PKG_PUBLISHERS CX_REGISTRY=file://${reg} ${cxbin} --allow-read ${pinned}')
	assert r7.exit_code == 0 && r7.output.contains('area: 12'), 'a #hash pinned load must run: ${r7.output}'
	// 8. bare name + CX_PKG_PUBLISHERS accepting the publisher → loads; naming
	// another DID → CXER4888
	good := xt_write(tmp, 'publishers.cxd', '[publishers [publisher name=shapes did="${did}"]]')
	r8 := os.execute('CX_PKG_PUBLISHERS=${good} CX_REGISTRY=file://${reg} ${cxbin} --allow-read ${bare}')
	assert r8.exit_code == 0 && r8.output.contains('area: 12'), 'a bare load with CX_PKG_PUBLISHERS accepting the publisher must run: ${r8.output}'
	other := xt_write(tmp, 'other.cxd', '[publishers [publisher name=shapes did="did:key:z6MkiaMbhXHNA4eJVCCj8dbzKzTgYDKf6crKgHVHid1F1WCT"]]')
	r9 := os.execute('CX_PKG_PUBLISHERS=${other} CX_REGISTRY=file://${reg} ${cxbin} --allow-read ${bare}')
	assert r9.exit_code != 0 && r9.output.contains('CXER4888'), 'a bare load whose accepted publisher is another DID must refuse CXER4888: ${r9.output}'
}

const xt_shop_feature = "[feature name=shop version=1.0.0
 [nouns [noun name=order singular=true [field name=oid type=int]]]
 [verbs [verb name=see-shop effect=observe scope=local consequence=none [intent [do :see-shop]] [reads order]]]
 [governance [grant verb=see-shop to=any]]
 [requirements [requirement kind=functional as=resident traces=see-shop [want 'to see'] [so 'seen']]]]"

// a feature `shop` (spec only) requiring dep@1.0.0, where dep carries a
// signature made for another manifest; prints '<shop manifest> <shop tree>'.
fn xt_feature_bad_dep_prog(reg string, spec string) string {
	return '[?lib \'cx-platform/xap\' as=xap]
[?lib \'cx-platform/store\' as=store]
[?lib \'cx-stdlib/crypto\' as=crypto]
[?lib \'cx-stdlib/did\' as=did]
[?lib \'cx-stdlib/io\' as=io]
[?let [= \$s [\$store:open "file://${reg}"]]
 [= \$kp [\$crypto:ed25519-keypair]]
 [= \$pub [\$did:key-create \$kp@public]]
 [= \$dt [\$xap:pkg-tree ([entry path=\'dep.cx\' \'[?def one scope=public () 1]\'])]]
 [= \$dd [?element "package" [?attr "name" "dep"] [?attr "version" "1.0.0"] [?attr "kind" "library"]
              [?element "publisher" [?attr "did" \$pub]]
              [?element "exports" [?element "def" [?attr "name" "dep/one"]]]]]
 [= \$ds [\$xap:pkg-seal \$s \$dt \$dd]]
 [= \$dm [\$store:get-doc \$s \$ds@manifest]]
 [= \$decoy [\$xap:pkg-sign [\$store:get-doc \$s [\$xap:pkg-seal \$s [\$xap:pkg-tree ([entry path=\'decoy.cx\' \'[?def z scope=public () 0]\'])] [?element "package" [?attr "name" "decoy"] [?attr "version" "1.0.0"] [?attr "kind" "library"] [?element "publisher" [?attr "did" \$pub]] [?element "exports" [?element "def" [?attr "name" "decoy/z"]]]]]@manifest] \$kp@private]]
 [= \$bad [?element "package" [?attr "name" "dep"] [?attr "version" "1.0.0"] [?attr "kind" "library"] [?attr "hash" \$dm@hash]
              [?element "publisher" [?attr "did" \$pub]]
              [?element "exports" [?element "def" [?attr "name" "dep/one"]]]
              \$decoy/signature]]
 [= \$dp [\$xap:pkg-publish \$s "dep" "1.0.0" [\$store:put-doc \$s \$bad]]]
 [= \$ft [\$xap:pkg-tree [?element "entry" [?attr "path" "shop.feature.cxd"] [\$io:read-file "${spec}"]]]]
 [= \$fd [?element "package" [?attr "name" "shop"] [?attr "version" "1.0.0"] [?attr "kind" "feature"]
              [?element "publisher" [?attr "did" \$pub]]
              [?element "requires" [?element "require" [?attr "library" "dep"] [?attr "versions" "1.0.0"]]]]]
 [= \$fs [\$xap:pkg-seal \$s \$ft \$fd]]
 [= \$mh [\$store:put-doc \$s [\$xap:pkg-sign [\$store:get-doc \$s \$fs@manifest] \$kp@private]]]
 [= \$fp [\$xap:pkg-publish \$s "shop" "1.0.0" \$mh]]
 [\$concat \$mh " " \$fs@hash]]
'
}

// Row 3 at host boot (DESIGN-33 §3): a deployment pinning, BY HASH, a
// feature whose required package fails its own verify refuses at boot with
// the dependency's code, naming it — never binding its socket. Before #33 the
// host verified the pinned feature only.
fn test_xap33_host_boot_refuses_a_feature_whose_required_package_fails_verify() {
	cxbin := testenv.cx_bin()
	tmp, reg := xt_tmp('boot')
	defer {
		os.rmdir_all(tmp) or {}
	}
	spec := xt_write(tmp, 'shop.feature.cxd', xt_shop_feature)
	r0 := os.execute('${cxbin} --allow-read --allow-write --allow-random ${xt_write(tmp,
		'publish.cx', xt_feature_bad_dep_prog(reg, spec))}')
	assert r0.exit_code == 0, 'publish failed (${r0.exit_code}): ${r0.output}'
	parts := r0.output.trim_space().trim("'").split(' ')
	assert parts.len == 2, 'publish printed: ${r0.output}'
	xdoc := xt_write(tmp, 'demo.xap.cxd', '[xap name=demo
  [roles [role name=resident rank=1]]
  [features [feature name=shop version=1.0.0 manifest=${parts[0]} hash=${parts[1]}]]]')
	port := 27250 + int(os.getpid() % 40)
	host := xt_write(tmp, 'host.cx', "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-platform/store' as=store]\n" +
		"[?lib 'cx-stdlib/io' as=io]\n" + '[?let [= \$xdoc [\$cx:parse [\$io:read-file "${xdoc}"]]]\n' +
		' [= \$x [\$first [?for [in \$e \$xdoc//xap] [yield \$e]]]]\n' +
		' [= \$ws [\$store:open "mem://"]]\n' +
		' [\$xap:host \$x {url: "http://127.0.0.1:${port}" store: \$ws}]]\n')
	// a host that boots serves until killed: the alarm ends it (no CXER4882
	// in its output, so the assert below names that case).
	r := os.execute('CX_REGISTRY=file://${reg} perl -e "alarm 20; exec @ARGV" ${cxbin} --allow-read --allow-write --allow-net=127.0.0.1:${port} --allow-env ${host} < /dev/null 2>&1')
	assert r.exit_code != 0, 'a host booted a feature whose required package fails verify: ${r.output}'
	assert r.output.contains('CXER4882') && r.output.contains('dep'), 'the boot refusal must carry the dependency\'s code CXER4882 and name it: ${r.output}'
}
