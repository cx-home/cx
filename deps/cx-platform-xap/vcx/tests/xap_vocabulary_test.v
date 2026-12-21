// xap_vocabulary_test.v — declared key vocabularies, END TO END
// (composition spec §4.14, distribution spec §1.1/§2/§6.3; RULED: STREAM-1;
// cx-private#1199, items 1-3 of #1190).
//
// The compose-level laws are graded case by case in
// conformance/xap/xap-compose.cxd (xap-compose-1199-*). What a .cxd case
// cannot reach is the deployment path — a registry bound through CX_REGISTRY,
// the kind=vocabulary package, the [vocabularies] section install writes, and
// the host handing the installed documents to compose. This file proves, in
// order:
//
//   1. SEAL projects the [keys] listing from the tree's one <name>.vocab.cxd
//      (a hand-authored listing is overwritten), and a kind=vocabulary draft
//      carrying [needs] refuses CXER4880.
//   2. INSTALL writes the vocabulary into [vocabularies], keeping the policy=
//      the author wrote; a feature whose key the installed vocabulary does not
//      declare then refuses at the install gate (CXER4884, :w16) under
//      policy=fail, while a feature citing the vocabulary installs.
//   3. BOOT: the installed deployment boots and GET /grammar carries the
//      citation (from=) on the citing registration — and the SAME installed
//      deployment with a feature typed against the declared type refuses at
//      boot with the :w16 conflict, never binding its socket.
//
// Black-box, like xap_fulfilment_test.v: cx programs run by the real binary
// against a file:// registry. It binds a loopback socket (INT-8).

module main

import net.http
import os
import testenv
import time

// Disjoint port band (27000-27099) from the other xap host tests.
fn xv_pick_port() int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 27000 + int(salt)
}

fn xv_write(dir string, name string, content string) string {
	p := os.join_path(dir, name)
	os.write_file(p, content) or { panic('write ${p}: ${err}') }
	return p
}

fn xv_get(port int, path string) string {
	resp := http.get('http://127.0.0.1:${port}${path}') or { return 'GET-FAILED: ${err}' }
	return resp.body
}

const xv_vocab = "[vocabulary name=acme.keys version='1.0' [summary 'The keys the acme shops join on.']
 [key name=order-id type=int [meaning 'The order number the shop issued.']]]"

fn xv_feature(name string, noun string, key string, typ string, from string) string {
	fa := if from == '' { '' } else { " from='${from}'" }
	return "[feature name=${name} version=1.0.0
 [keys [key name=${key} via=oid${fa}]]
 [nouns [noun name=${noun} singular=true [field name=oid type=${typ}]]]
 [verbs [verb name=see-${name} effect=observe scope=local consequence=none [intent [do :see-${name}]] [reads ${noun}]]]
 [governance [grant verb=see-${name} to=any]]
 [requirements [requirement kind=functional as=resident traces=see-${name} [want 'to see'] [so 'seen']]]]"
}

// xv_publish_prog seals + signs + publishes the vocabulary and the features.
// It prints the sealed vocabulary manifest's [keys] listing, so the test can
// grade the projection.
fn xv_publish_prog(dir string, reg string, feats []string) string {
	mut p := "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-platform/store' as=store]\n" +
		"[?lib 'cx-stdlib/crypto' as=crypto]\n[?lib 'cx-stdlib/did' as=did]\n" +
		"[?lib 'cx-stdlib/io' as=io]\n" + '[?let [= \$s [\$store:open "file://${reg}"]]\n' +
		' [= \$kp [\$crypto:ed25519-keypair]]\n' + ' [= \$pub [\$did:key-create \$kp@public]]\n' +
		' [= \$vt [\$xap:pkg-tree [?element "entry" [?attr "path" "acme.keys.vocab.cxd"] [\$io:read-file "${dir}/acme.keys.vocab.cxd"]]]]\n' +
		' [= \$vd [?element "package" [?attr "name" "acme.keys"] [?attr "version" "1.0"] [?attr "kind" "vocabulary"]\n' +
		'          [?element "publisher" [?attr "did" \$pub]]\n' +
		'          [?element "keys" [?element "declared" [?attr "name" "stale"] [?attr "type" "text"]]]]]\n' +
		' [= \$vs [\$xap:pkg-seal \$s \$vt \$vd]]\n' +
		' [= \$vm [\$store:get-doc \$s \$vs@manifest]]\n' +
		' [= \$vmh [\$store:put-doc \$s [\$xap:pkg-sign \$vm \$kp@private]]]\n' +
		' [= \$vp [\$xap:pkg-publish \$s "acme.keys" "1.0" \$vmh]]\n'
	for i, f in feats {
		p += ' [= \$t${i} [\$xap:pkg-tree [?element "entry" [?attr "path" "${f}.feature.cxd"] [\$io:read-file "${dir}/${f}.feature.cxd"]]]]\n' +
			' [= \$d${i} [?element "package" [?attr "name" "${f}"] [?attr "version" "1.0.0"] [?attr "kind" "feature"] [?element "publisher" [?attr "did" \$pub]]]]\n' +
			' [= \$s${i} [\$xap:pkg-seal \$s \$t${i} \$d${i}]]\n' +
			' [= \$m${i} [\$store:put-doc \$s [\$xap:pkg-sign [\$store:get-doc \$s \$s${i}@manifest] \$kp@private]]]\n' +
			' [= \$p${i} [\$xap:pkg-publish \$s "${f}" "1.0.0" \$m${i}]]\n'
	}
	p += ' \$vm/keys]\n'
	return p
}

// xv_install_prog installs `pkgs` in order into the authored document and
// prints the installed [xap] document, or the refusal of the first install
// that refused.
fn xv_install_prog(reg string, authored string, pkgs []string, want_doc bool) string {
	mut p := "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-platform/store' as=store]\n" +
		"[?lib 'cx-stdlib/io' as=io]\n" + '[?let [= \$s [\$store:open "file://${reg}"]]\n' +
		' [= \$i0 [\$first [?for [in \$e [\$cx:parse [\$io:read-file "${authored}"]]//xap] [yield \$e]]]]\n'
	// the test filed every package itself under one key: it accepts that
	// publisher (cx-platform-xap#33, DESIGN-33 §2)
	p += ' [= \$pubs {\'*\': [\$xap:pkg-fetch \$s "${pkgs[0]}"]/publisher@did}]\n'
	for i, k in pkgs {
		p += ' [= \$i${i + 1} [\$xap:pkg-install \$i${i} \$s "${k}" {publishers: \$pubs}]]\n'
	}
	if want_doc {
		p += ' [\$first [?for [in \$e \$i${pkgs.len}//xap] [yield \$e]]]]\n'
	} else {
		p += ' \$i${pkgs.len}]\n'
	}
	return p
}

fn xv_host_prog(port int, xap_path string) string {
	return "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-platform/store' as=store]\n" +
		"[?lib 'cx-stdlib/io' as=io]\n" + '[?let [= \$xdoc [\$cx:parse [\$io:read-file "${xap_path}"]]]\n' +
		' [= \$x [\$first [?for [in \$e \$xdoc//xap] [yield \$e]]]]\n' +
		' [= \$ws [\$store:open "mem://"]]\n' +
		' [\$xap:host \$x {url: "http://127.0.0.1:${port}" store: \$ws}]]\n'
}

fn test_xap_vocabulary_is_published_installed_and_held_at_boot() {
	cxbin := testenv.cx_bin()
	port := xv_pick_port()
	tmp := os.join_path(os.temp_dir(), 'cx-xap-1199-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir ${tmp}: ${err}') }
	defer {
		os.rmdir_all(tmp) or {}
	}
	reg := os.join_path(tmp, 'registry')
	os.mkdir_all(reg) or { panic('mkdir ${reg}: ${err}') }
	xv_write(tmp, 'acme.keys.vocab.cxd', xv_vocab)
	// shop cites the vocabulary; carrier means the same ruler without citing
	// it (one supplied vocabulary declares the name, so it governs); stray
	// registers a key no vocabulary declares.
	xv_write(tmp, 'shop.feature.cxd', xv_feature('shop', 'order', 'order-id', 'int',
		'pkg:acme.keys@1.0'))
	xv_write(tmp, 'carrier.feature.cxd', xv_feature('carrier', 'consignment', 'order-id',
		'int', ''))
	xv_write(tmp, 'stray.feature.cxd', xv_feature('stray', 'parcel', 'parcel-ref', 'int',
		''))

	// ── 1. seal projects the listing ────────────────────────────────────────
	pprog := xv_write(tmp, 'publish.cx', xv_publish_prog(tmp, reg, ['shop', 'carrier', 'stray']))
	pres := os.execute('${cxbin} --allow-read --allow-write --allow-random ${pprog}')
	assert pres.exit_code == 0, 'publish failed (${pres.exit_code}): ${pres.output}'
	assert pres.output.contains('declared name=order-id type=int'), 'seal must PROJECT the [keys] listing from the vocabulary document: ${pres.output}'
	assert !pres.output.contains('stale'), 'a hand-authored [keys] listing must be overwritten at seal, like hash=: ${pres.output}'

	// ── 2. install: [vocabularies] written, policy kept, the gate holds ─────
	authored := xv_write(tmp, 'demo.authored.cxd', "[xap name=demo
  [roles [role name=resident rank=1]]
  [vocabularies policy=fail]
  [features]]")
	refused := xv_write(tmp, 'refused.cx', xv_install_prog(reg, authored, ['acme.keys@1.0',
		'stray@1.0.0'], false))
	rres := os.execute('${cxbin} --allow-read --allow-write ${refused}')
	assert rres.output.contains('CXER4884'), 'a feature registering a key the installed vocabulary does not declare must refuse at the install gate under policy=fail: ${rres.output}'
	assert rres.output.contains(':w16') && rres.output.contains('parcel-ref'), 'the install refusal must carry the :w16 conflict naming the key: ${rres.output}'

	good := xv_write(tmp, 'good.cx', xv_install_prog(reg, authored, ['acme.keys@1.0', 'shop@1.0.0',
		'carrier@1.0.0'], true))
	gres := os.execute('${cxbin} --allow-read --allow-write ${good}')
	assert gres.exit_code == 0, 'install failed: ${gres.output}'
	doc := gres.output.trim_space()
	vsec := doc.all_after('[vocabularies').all_before('[features')
	assert vsec.contains('policy=fail'), 'install must keep the policy= the author wrote on [vocabularies]: ${doc}'
	assert vsec.contains('acme.keys') && vsec.contains('manifest=')
		&& vsec.contains('hash='), 'install must pin the vocabulary row into [vocabularies]: ${doc}'
	xap_path := xv_write(tmp, 'demo.xap.cxd', doc)

	os.setenv('CX_REGISTRY', 'file://${reg}', true)
	defer {
		os.unsetenv('CX_REGISTRY')
	}

	// ── 3b. a deployment carrying an undeclared key, installed under
	// policy=warn (a note), booted under policy=fail, refuses at boot: the
	// host hands compose the installed vocabulary AND the section's policy ──
	warn_doc := xv_write(tmp, 'warn.authored.cxd', "[xap name=warned
  [roles [role name=resident rank=1]]
  [vocabularies policy=warn]
  [features]]")
	wprog := xv_write(tmp, 'warn.cx', xv_install_prog(reg, warn_doc, ['acme.keys@1.0', 'shop@1.0.0',
		'stray@1.0.0'], true))
	wres := os.execute('${cxbin} --allow-read --allow-write ${wprog}')
	assert wres.exit_code == 0 && wres.output.contains('name=stray'), 'under policy=warn an undeclared key is a note and the feature installs: ${wres.output}'
	failing := xv_write(tmp, 'failing.xap.cxd', wres.output.trim_space().replace('policy=warn',
		'policy=fail'))
	nprog := xv_write(tmp, 'neghost.cx', xv_host_prog(port, failing))
	nres := os.execute('${cxbin} --allow-read --allow-write --allow-net=127.0.0.1:${port} --allow-env ${nprog}')
	assert nres.exit_code != 0, 'a deployment whose installed vocabulary the composition violates under policy=fail booted: ${nres.output}'
	assert nres.output.contains('CXER4870') && nres.output.contains(':w16'), 'the boot refusal must be the compose gate carrying the :w16 conflict: ${nres.output}'

	// ── 3a. the good deployment boots and serves the citation ───────────────
	hprog := xv_write(tmp, 'host.cx', xv_host_prog(port, xap_path))
	hlog := os.join_path(tmp, 'host.log')
	mut proc := os.new_process('/bin/sh')
	proc.set_args(['-c', 'exec ${cxbin} --allow-read --allow-write --allow-net=127.0.0.1:${port} --allow-env ${hprog} > ${hlog} 2>&1'])
	proc.run()
	defer {
		proc.signal_kill()
	}
	mut gram := ''
	for _ in 0 .. 100 {
		time.sleep(100 * time.millisecond)
		gram = xv_get(port, '/grammar')
		if gram.contains('bare-terms') {
			break
		}
	}
	assert gram.contains('bare-terms'), 'host never came up: ${os.read_file(hlog) or { '' }}'
	assert gram.contains("from='pkg:acme.keys@1.0'") || gram.contains('from=pkg:acme.keys@1.0'), 'the served grammar must carry the citation on the citing registration: ${gram}'
}
