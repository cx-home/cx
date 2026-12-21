// xap_fulfilment_test.v — the kit ↔ fulfilment binding, END TO END (#1359,
// RULED: 1359-b).
//
// A KIT is N `[feature …]` documents in one `[features]` block and their verbs
// ARE the contract: `weather` and `billing` here, neither declaring a `[source]`
// and neither shipping a §1.2 module. A FULFILMENT is an ordinary feature
// package — `acme` — whose document carries one
// `[fulfils feature=<kit feature> revision=<the kit document's Tier-1 address>]`
// row per contract it stands behind. The DEPLOYMENT selects, with one
// `[fulfilment package=acme features='*']` row beside its `[feature]` rows.
//
// What this file proves, in the order the four checks run (and, last, the
// feature→package dispatch map of FDISP-1 — its own test below):
//
//   1. COMPOSE WITH THE SELECTION (composition spec §4.3b; RULED: 1359-b) —
//      the optional trailing `{selection: <the deployment's [features …]>}`
//      map runs the three compose-time checks and the composition reports
//      ok=true, while the same three documents composed with a `revision=`
//      that is not the kit's refuse `CXER4903`.
//   2. INSTALL AND BOOT — `[$xap:pkg-install]` turns the AUTHORED deployment
//      into the stage-1 one a host boots, writing `version=`/`manifest=`/
//      `hash=` onto the `[fulfilment]` row exactly as onto a `[feature]` row
//      (distribution spec §6 stage 1) and enabling the selected package as
//      nobody's feature. The host then acquires that row through the same
//      verify chain the contracts take (§6.3 step 1) and boots; the NEGATIVE
//      deployment, whose `billing` nothing stands behind, refuses `CXER4906`
//      and never binds its socket.
//   3. ONE VERB DISPATCHED (§6's dispatch paragraph) — `GET /surface/weather`
//      answers the readout `acme.cx` computed, under the KIT feature's name.
//   4. THE PROJECTION — `GET /grammar` carries `weather/see` and
//      `billing/charge` and NOT one `acme/…` verb: what stands behind a
//      contract is a deployment fact no caller resolves against.
//
// Black-box, like xap_host_real_test.v: publish and host are cx programs run by
// the real binary against a file:// registry bound through CX_REGISTRY. It
// binds a loopback socket, so it is a real-socket step (INT-8).

module main

import net.http
import os
import testenv
import time

fn xf_cx_binary() string {
	return testenv.cx_bin()
}

// Port band 28500-28599. It was 26900-26999, which xap_umbrella_test.v's
// auth lanes 0 and 1 salt too (26900-26989), and the loop runs both files side
// by side: the umbrella's mutual-auth host lost its port to this file's kit
// host and read its grammar ('unauthenticated /grammar admitted: 200 ...
// billing ... weather'). 28500-28599 sits between xap_surface_routes_test.v's
// 28100-28499 and the 28600+ bands.
fn xf_pick_port() int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 28500 + int(salt)
}

fn xf_write(dir string, name string, content string) string {
	p := os.join_path(dir, name)
	os.write_file(p, content) or { panic('write ${p}: ${err}') }
	return p
}

fn xf_get(port int, path string) string {
	resp := http.get('http://127.0.0.1:${port}${path}') or { return 'GET-FAILED: ${err}' }
	return resp.body
}

fn xf_process(cxbin string, args []string, log string) &os.Process {
	mut proc := os.new_process('/bin/sh')
	proc.set_args(['-c', 'exec ${cxbin} ${args.join(' ')} > ${log} 2>&1'])
	proc.run()
	return proc
}

// ── the kit: two contracts, no [source], no module ──────────────────────────
const xf_weather_spec = "[feature name=weather version=1.0.0
 [nouns [noun name=reading singular=true [field name=degrees type=int]]]
 [verbs [verb name=see effect=observe scope=local consequence=none [intent [do :see]] [reads reading]]]
 [governance [grant verb=see to=any]]
 [requirements [requirement kind=functional as=resident traces=see [want 'to see the weather'] [so 'the day is planned']]]]"

const xf_billing_spec = "[feature name=billing version=1.0.0
 [nouns [noun name=invoice singular=true [field name=amount type=int]]]
 [verbs [verb name=charge effect=act scope=shared consequence=reversible [intent [do :charge]] [writes invoice]]]
 [governance [grant verb=charge to=resident]]
 [requirements [requirement kind=functional as=resident traces=charge [want 'to be billed'] [so 'the account settles']]]]"

// ── the fulfilment's §1.2 module. It answers under the KIT feature's name:
// nothing in it says `weather` or `billing`, because a fulfilment is written
// against a contract and the deployment decides which contract it serves. ──
const xf_acme_code = "[?def readout scope=public impure (\$host \$t)
  [?element 'readout' [?attr 'served-by' 'acme'] [?attr 'tenant' [\$concat '' \$host@tenant]]]]
[?def apply scope=public impure (\$verb \$intent \$host) \$verb]"

// xf_acme_spec builds the fulfilment document against the two revisions the
// publish step measured — the Tier-1 content addresses of the kit DOCUMENTS,
// which is the pin `[fulfils revision=]` carries and the value §4.3b check 1
// compares against the document being composed.
fn xf_acme_spec(wrev string, brev string) string {
	return "[feature name=acme version=1.0.0
 [fulfils feature=weather revision='${wrev}']
 [fulfils feature=billing revision='${brev}']
 [source [gateway name=acme kind=api priority=1]]
 [nouns [noun name=reading singular=true [field name=degrees type=int]]
        [noun name=invoice singular=true [field name=amount type=int]]]
 [verbs
  [verb name=see effect=observe scope=local consequence=none [intent [do :see]] [reads reading]]
  [verb name=charge effect=act scope=shared consequence=reversible [intent [do :charge]] [writes invoice]]]
 [governance [grant verb=see to=any] [grant verb=charge to=resident]]
 [requirements
  [requirement kind=functional as=resident traces=see [want 'to see the weather'] [so 'the day is planned']]
  [requirement kind=functional as=resident traces=charge [want 'to be billed'] [so 'the account settles']]]]"
}

// xf_revs_prog prints the Tier-1 address of each kit document — the SAME value
// `[$store:put-doc]` gives the parsed document, which is what the compose gate
// recomputes from the document it is handed.
fn xf_revs_prog(dir string) string {
	return "[?lib 'cx-platform/store' as=store]\n[?lib 'cx-stdlib/io' as=io]\n" +
		'[?let [= \$s [\$store:open "mem://"]]\n' +
		' [= \$w [\$first [?for [in \$e [\$cx:parse [\$io:read-file "${dir}/weather.feature.cxd"]]//feature] [yield \$e]]]]\n' +
		' [= \$b [\$first [?for [in \$e [\$cx:parse [\$io:read-file "${dir}/billing.feature.cxd"]]//feature] [yield \$e]]]]\n' +
		' [\$concat [\$store:put-doc \$s \$w] " " [\$store:put-doc \$s \$b]]]\n'
}

// xf_publish_prog seals and publishes the two kit packages (spec layer only)
// and the fulfilment package (spec layer + its `acme.cx` module) into the
// registry. The DEPLOYMENT's pins are not read from here — `[$xap:pkg-install]`
// writes them onto the authored document below.
fn xf_publish_prog(dir string, reg string) string {
	return "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-platform/store' as=store]\n" +
		"[?lib 'cx-stdlib/crypto' as=crypto]\n[?lib 'cx-stdlib/did' as=did]\n" +
		"[?lib 'cx-stdlib/io' as=io]\n" +
		'[?let [= \$s [\$store:open "file://${reg}"]]\n' +
		' [= \$kp [\$crypto:ed25519-keypair]]\n' +
		' [= \$pub [\$did:key-create \$kp@public]]\n' +
		' [= \$wspec [\$io:read-file "${dir}/weather.feature.cxd"]]\n' +
		' [= \$bspec [\$io:read-file "${dir}/billing.feature.cxd"]]\n' +
		' [= \$aspec [\$io:read-file "${dir}/acme.feature.cxd"]]\n' +
		' [= \$acode [\$io:read-file "${dir}/acme.cx"]]\n' +
		' [= \$tw [\$xap:pkg-tree [?element "entry" [?attr "path" "weather.feature.cxd"] \$wspec]]]\n' +
		' [= \$dw [?element "package" [?attr "name" "weather"] [?attr "version" "1.0.0"] [?attr "kind" "feature"]\n' +
		'          [?element "publisher" [?attr "did" \$pub]]]]\n' +
		' [= \$sw [\$xap:pkg-seal \$s \$tw \$dw]]\n' +
		' [= \$mw [\$store:put-doc \$s [\$xap:pkg-sign [\$store:get-doc \$s \$sw@manifest] \$kp@private]]]\n' +
		' [= \$pw [\$xap:pkg-publish \$s "weather" "1.0.0" \$mw]]\n' +
		' [= \$tb [\$xap:pkg-tree [?element "entry" [?attr "path" "billing.feature.cxd"] \$bspec]]]\n' +
		' [= \$db [?element "package" [?attr "name" "billing"] [?attr "version" "1.0.0"] [?attr "kind" "feature"]\n' +
		'          [?element "publisher" [?attr "did" \$pub]]]]\n' +
		' [= \$sb [\$xap:pkg-seal \$s \$tb \$db]]\n' +
		' [= \$mb [\$store:put-doc \$s [\$xap:pkg-sign [\$store:get-doc \$s \$sb@manifest] \$kp@private]]]\n' +
		' [= \$pb [\$xap:pkg-publish \$s "billing" "1.0.0" \$mb]]\n' +
		' [= \$ta [\$xap:pkg-tree ([?element "entry" [?attr "path" "acme.feature.cxd"] \$aspec], [?element "entry" [?attr "path" "acme.cx"] \$acode])]]\n' +
		' [= \$da [?element "package" [?attr "name" "acme"] [?attr "version" "1.0.0"] [?attr "kind" "feature"]\n' +
		'          [?element "publisher" [?attr "did" \$pub]]\n' +
		'          [?element "exports" [?element "def" [?attr "name" "acme/readout"]] [?element "def" [?attr "name" "acme/apply"]]]]]\n' +
		' [= \$sa [\$xap:pkg-seal \$s \$ta \$da]]\n' +
		' [= \$ma [\$store:put-doc \$s [\$xap:pkg-sign [\$store:get-doc \$s \$sa@manifest] \$kp@private]]]\n' +
		' [= \$pa [\$xap:pkg-publish \$s "acme" "1.0.0" \$ma]]\n' +
		' [\$concat \$mw " " \$sw@hash " " \$mb " " \$sb@hash " " \$ma " " \$sa@hash]]\n'
}

// xf_compose_prog runs the compose gate directly over the three documents and
// the deployment's own `[features]` block — the POSITIVE report and the grammar
// it composes. The three refusals are graded case by case in
// conformance/xap/xap-compose.cxd (173/174/175, gate=enforced).
fn xf_compose_prog(dir string) string {
	return "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-stdlib/io' as=io]\n" +
		'[?let [= \$w [\$first [?for [in \$e [\$cx:parse [\$io:read-file "${dir}/weather.feature.cxd"]]//feature] [yield \$e]]]]\n' +
		' [= \$b [\$first [?for [in \$e [\$cx:parse [\$io:read-file "${dir}/billing.feature.cxd"]]//feature] [yield \$e]]]]\n' +
		' [= \$a [\$first [?for [in \$e [\$cx:parse [\$io:read-file "${dir}/acme.feature.cxd"]]//feature] [yield \$e]]]]\n' +
		' [= \$sel [features [feature name=weather] [feature name=billing]\n' +
		"                    [fulfilment package='acme' features='*']]]\n" +
		' [= \$ok [\$xap:compose-report \$w \$b \$a {selection: \$sel}]]\n' +
		' [= \$g [\$xap:compose \$w \$b \$a {selection: \$sel}]]\n' +
		' [probe \$ok \$g]]\n'
}

fn xf_host_prog(port int, xap_path string) string {
	return "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-platform/store' as=store]\n" +
		"[?lib 'cx-stdlib/io' as=io]\n" +
		'[?let [= \$xdoc [\$cx:parse [\$io:read-file "${xap_path}"]]]\n' +
		' [= \$x [\$first [?for [in \$e \$xdoc//xap] [yield \$e]]]]\n' +
		' [= \$ws [\$store:open "mem://"]]\n' +
		' [\$xap:host \$x {url: "http://127.0.0.1:${port}" store: \$ws}]]\n'
}

// xf_authored_doc is the deployment as a HUMAN writes it — stage 0, the only
// form an author can write: `package=` on each row and not one pin. The pins
// below come from `[$xap:pkg-install]`, never from this file (RULED: 1359-a —
// a fulfilment is hash-pinned by install exactly as a [feature package=] row
// is, or it is not pinned at all).
fn xf_authored_doc(name string, dir string, fulfilment_features string) string {
	return '[xap name=${name}
  [roles [role name=resident rank=1] [role name=guest rank=0]]
  [features
    [feature name=weather package=\'${dir}/weather.feature.cxd\']
    [feature name=billing package=\'${dir}/billing.feature.cxd\']
    [fulfilment package=\'acme\' features=\'${fulfilment_features}\']]]'
}

// xf_install_prog runs the real consumer pipeline over the AUTHORED document —
// the two contracts and then the package the deployment selected — and prints
// the installed document it hands back. Stage 1 is what a host boots, and it is
// produced here rather than written by hand, so a `[fulfilment]` row that
// install failed to pin would fail this test rather than pass it unnoticed.
fn xf_install_prog(reg string, authored string) string {
	return "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-platform/store' as=store]\n" +
		"[?lib 'cx-stdlib/io' as=io]\n" +
		'[?let [= \$s [\$store:open "file://${reg}"]]\n' +
		' [= \$x0 [\$first [?for [in \$e [\$cx:parse [\$io:read-file "${authored}"]]//xap] [yield \$e]]]]\n' +
		' [= \$pubs {\'*\': [\$xap:pkg-fetch \$s "weather@1.0.0"]/publisher@did}]\n' +
		' [= \$i1 [\$xap:pkg-install \$x0 \$s "weather@1.0.0" {publishers: \$pubs}]]\n' +
		' [= \$i2 [\$xap:pkg-install \$i1 \$s "billing@1.0.0" {publishers: \$pubs}]]\n' +
		' [= \$i3 [\$xap:pkg-install \$i2 \$s "acme@1.0.0" {publishers: \$pubs}]]\n' +
		' [\$first [?for [in \$e \$i3//xap] [yield \$e]]]]\n'
}

// xf_install writes the authored document, installs all three packages into it,
// and returns the path of the stage-1 document a host boots.
fn xf_install(cxbin string, tmp string, reg string, name string, fulfilment_features string) string {
	authored := xf_write(tmp, '${name}.authored.cxd', xf_authored_doc(name, tmp, fulfilment_features))
	prog := xf_write(tmp, '${name}.install.cx', xf_install_prog(reg, authored))
	res := os.execute('${cxbin} --allow-read --allow-write --allow-env ${prog}')
	assert res.exit_code == 0, 'pkg-install of the authored deployment failed: ${res.output}'
	doc := res.output.trim_space()
	assert doc.contains('manifest='), 'pkg-install returned no manifest= pin, so stage 1 is not under test: ${doc}'
	// THE ROW THIS ISSUE ADDS. `[$xap:pkg-install]`'s enable step merges
	// version=, manifest= and hash= into the `[fulfilment]` row, preserving
	// package= and features= — a fulfilment is hash-pinned by install exactly
	// as a `[feature package=]` row is. Without this the host refuses the row
	// as AUTHORED and no deployment could ever boot a fulfilment.
	ful := doc.all_after('[fulfilment').all_before(']')
	assert ful.contains('manifest='), 'the [fulfilment] row was not pinned by install: ${doc}'
	assert ful.contains('hash='), 'the [fulfilment] row carries no content pin: ${doc}'
	assert ful.contains('version='), 'the [fulfilment] row carries no version pin: ${doc}'
	assert ful.contains('features='), 'features= must SURVIVE the install — the stages are additive: ${doc}'
	assert !doc.contains('feature name=acme'), 'the selected package must not be enabled as a feature of its own: ${doc}'
	return xf_write(tmp, '${name}.xap.cxd', doc)
}

fn test_xap_kit_is_fulfilled_by_a_selected_package_end_to_end() {
	cxbin := xf_cx_binary()
	port := xf_pick_port()
	tmp := os.join_path(os.temp_dir(), 'cx-xap-1359-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir ${tmp}: ${err}') }
	defer {
		os.rmdir_all(tmp) or {}
	}
	reg := os.join_path(tmp, 'registry')
	os.mkdir_all(reg) or { panic('mkdir ${reg}: ${err}') }
	xf_write(tmp, 'weather.feature.cxd', xf_weather_spec)
	xf_write(tmp, 'billing.feature.cxd', xf_billing_spec)
	xf_write(tmp, 'acme.cx', xf_acme_code)

	// ── the revisions the fulfilment is written against ─────────────────────
	revs_prog := xf_write(tmp, 'revs.cx', xf_revs_prog(tmp))
	rres := os.execute('${cxbin} --allow-read ${revs_prog}')
	assert rres.exit_code == 0, 'reading the kit documents\' Tier-1 addresses failed: ${rres.output}'
	revs := rres.output.trim_space().trim("'").split(' ')
	assert revs.len == 2, 'unexpected revision output: ${rres.output}'
	wrev, brev := revs[0], revs[1]
	assert wrev.starts_with('sha2-256:'), 'a revision must be a tagged Tier-1 address: ${wrev}'
	assert wrev != brev, 'two different contracts must not share one address: ${wrev}'
	xf_write(tmp, 'acme.feature.cxd', xf_acme_spec(wrev, brev))

	// ── 1. the compose gate, with the selection ─────────────────────────────
	cprog := xf_write(tmp, 'compose.cx', xf_compose_prog(tmp))
	cres := os.execute('${cxbin} --allow-read ${cprog}')
	assert cres.exit_code == 0, 'the compose probe failed: ${cres.output}'
	cout := cres.output
	assert cout.contains('ok=true'), 'a kit whose contracts are claimed at their revision and covered verb for verb by one selected package must compose: ${cout}'
	assert cout.contains('weather/see') && cout.contains('billing/charge'), 'the composed grammar must carry the KIT\'s verbs: ${cout}'
	assert !cout.contains('acme/see') && !cout.contains('acme/charge'), 'a document the selection bound as a fulfilment must NOT reach the composed grammar — every projection reads the kit and never sees the rival: ${cout}'

	// ── publish all three packages ──────────────────────────────────────────
	pub_prog := xf_write(tmp, 'publish.cx', xf_publish_prog(tmp, reg))
	pres := os.execute('${cxbin} --allow-read --allow-write --allow-random ${pub_prog}')
	assert pres.exit_code == 0, 'publish failed (${pres.exit_code}): ${pres.output}'

	os.setenv('CX_REGISTRY', 'file://${reg}', true)
	defer {
		os.unsetenv('CX_REGISTRY')
	}

	// ── 2b. the NEGATIVE deployment: nothing stands behind `billing` ────────
	neg_path := xf_install(cxbin, tmp, reg, 'unfulfilled', 'weather')
	neg_prog := xf_write(tmp, 'neghost.cx', xf_host_prog(port, neg_path))
	nres := os.execute('${cxbin} --allow-read --allow-write --allow-net=127.0.0.1:${port} --allow-env ${neg_prog}')
	assert nres.exit_code != 0, 'a deployment carrying a contract nobody fulfils booted (exit 0): ${nres.output}'
	assert nres.output.contains('CXER4906'), 'the boot refusal is not the unfulfilled-contract code: ${nres.output}'
	assert nres.output.contains('billing'), 'the refusal must NAME the unfulfilled contract: ${nres.output}'
	assert nres.output.contains('1 feature(s)'), 'the refusal must name EVERY unfulfilled contract and no other: ${nres.output}'

	// ── 2a. the POSITIVE deployment boots ───────────────────────────────────
	xap_path := xf_install(cxbin, tmp, reg, 'kit-demo', '*')
	host_prog := xf_write(tmp, 'host.cx', xf_host_prog(port, xap_path))
	hlog := os.join_path(tmp, 'host.log')
	mut proc := xf_process(cxbin, ['--allow-read', '--allow-write', '--allow-net=127.0.0.1:${port}',
		'--allow-env', host_prog], hlog)
	defer {
		proc.signal_kill()
	}
	mut up := false
	for _ in 0 .. 100 {
		time.sleep(100 * time.millisecond)
		g := xf_get(port, '/grammar')
		if g.contains('bare-terms') {
			up = true
			break
		}
	}
	if !up {
		panic('host never came up: ${os.read_file(hlog) or { '' }}')
	}

	// ── 4. the projection reads the KIT and never the rival ─────────────────
	gram := xf_get(port, '/grammar')
	assert gram.contains('weather/see'), 'the served grammar is missing the kit verb: ${gram}'
	assert gram.contains('billing/charge'), 'the served grammar is missing the kit verb: ${gram}'
	assert !gram.contains('acme/see'), 'the served grammar shows the fulfilment\'s verbs: ${gram}'
	feats := xf_get(port, '/features')
	assert feats.contains('name=weather') && feats.contains('name=billing'), '/features must list the kit: ${feats}'
	assert !feats.contains('name=acme'), '/features must not list what stands behind a contract: ${feats}'

	// ── 3. one verb dispatched: the readout is acme.cx's, under the kit's name
	ro := xf_get(port, '/surface/weather')
	assert ro.contains('acme'), 'the kit feature\'s readout did not reach the selected fulfilment\'s §1.2 entry point: ${ro}\n---\n${os.read_file(hlog) or { '' }}'
	assert ro.contains('kit-demo'), 'the deployment context did not reach the fulfilment\'s readout: ${ro}'
	rob := xf_get(port, '/surface/billing')
	assert rob.contains('acme'), 'the SECOND contract of the kit dispatches to the same selected package: ${rob}'
}

// ── FDISP-1: the host dispatches a verb through a feature→package map ────────
//
// RULED: FDISP-1 (Letter 80 = (d)), KIT4-2. A package's name stays free of
// its features' names, and a package may carry several features. The
// deployment names PACKAGES (a `[feature]` row's `name=` is the manifest's
// name, as `[$xap:pkg-install]` writes it); the host builds, at boot, a map
// from every feature document each package carries to that package, and a
// verb reaches the §1.2 module of the package that carries its feature:
//
//   * `order-pipeline` carries ONE feature, `order-events` — an act on
//     `order-events/publish` reaches order-pipeline.cx's `apply`, and
//     `GET /surface/order-events` its `readout`;
//   * `twin` carries TWO, `alpha` and `beta` — both compose, and an act on
//     each reaches twin.cx's `apply` (KIT4-2);
//   * a deployment granting a verb whose feature NO package declares —
//     `order-pipeline/publish` (the package's own name) and `gamma/ping` —
//     refuses at boot with CXER4906, every such row listed as a
//     `[refusal feature= code=]` child (KIT4-3's shape), and never serves.
//
// The probe of dispatch is the module's `apply` answer: it REFUSES with a
// reason naming the package and the verb, so the host's ack says which module
// the act reached — an act that reached no module is acked ok=true with no
// reason at all, which is what the host answered before the map.

const fd_events_spec = "[feature name=order-events version=1.0.0
 [nouns [noun name=order-event singular=true [field name=order type=text]]]
 [verbs [verb name=publish effect=act scope=shared consequence=reversible [intent [do :publish [order]]] [writes order-event]]]
 [governance [grant verb=publish to=any]]
 [requirements [requirement kind=functional as=operator traces=publish [want 'to publish an order event'] [so 'the order is known downstream']]]]"

const fd_alpha_spec = "[feature name=alpha version=1.0.0
 [nouns [noun name=signal singular=true [field name=at type=text]]]
 [verbs [verb name=ping effect=act scope=shared consequence=reversible [intent [do :ping [at]]] [writes signal]]]
 [governance [grant verb=ping to=any]]
 [requirements [requirement kind=functional as=operator traces=ping [want 'to ping'] [so 'the line is known alive']]]]"

const fd_beta_spec = "[feature name=beta version=1.0.0
 [nouns [noun name=echo singular=true [field name=at type=text]]]
 [verbs [verb name=pong effect=act scope=shared consequence=reversible [intent [do :pong [at]]] [writes echo]]]
 [governance [grant verb=pong to=any]]
 [requirements [requirement kind=functional as=operator traces=pong [want 'to answer a ping'] [so 'the line is known alive both ways']]]]"

// fd_module is a package's §1.2 module: it names its PACKAGE, never a feature.
fn fd_module(pkg string) string {
	return "[?def readout scope=public impure (\$host \$t)
  [?element 'readout' [?attr 'served-by' '${pkg}']]]
[?def apply scope=public impure (\$verb \$intent \$host)
  [refused reason=[\$concat 'dispatched-to-${pkg}:' \$verb]]]"
}

// fd_publish_prog seals and publishes the two packages: order-pipeline (one
// feature document, order-events.feature.cxd) and twin (two, alpha's and
// beta's), each with its module at `<package>.cx`.
fn fd_publish_prog(dir string, reg string) string {
	return "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-platform/store' as=store]\n" +
		"[?lib 'cx-stdlib/crypto' as=crypto]\n[?lib 'cx-stdlib/did' as=did]\n" +
		"[?lib 'cx-stdlib/io' as=io]\n" +
		"[?def published scope=private impure [effects [read] [write] [random]] [returns any] (\$s \$kp \$pkg::string \$entries)\n" +
		'  [?let [= \$tree [\$xap:pkg-tree \$entries]]\n' +
		'        [= \$draft [?element "package" [?attr "name" \$pkg] [?attr "version" "1.0.0"] [?attr "kind" "feature"]\n' +
		'                    [?element "publisher" [?attr "did" [\$did:key-create \$kp@public]]]\n' +
		'                    [?element "exports" [?element "def" [?attr "name" [\$concat \$pkg "/readout"]]]\n' +
		'                                        [?element "def" [?attr "name" [\$concat \$pkg "/apply"]]]]]]\n' +
		'        [= \$sealed [\$xap:pkg-seal \$s \$tree \$draft]]\n' +
		'        [= \$mh [\$store:put-doc \$s [\$xap:pkg-sign [\$store:get-doc \$s \$sealed@manifest] \$kp@private]]]\n' +
		'    [\$xap:pkg-publish \$s \$pkg "1.0.0" \$mh]]]\n' +
		'[?let [= \$s [\$store:open "file://${reg}"]]\n' +
		' [= \$kp [\$crypto:ed25519-keypair]]\n' +
		' ([\$published \$s \$kp "order-pipeline"\n' +
		'    ([?element "entry" [?attr "path" "order-events.feature.cxd"] [\$io:read-file "${dir}/order-events.feature.cxd"]],\n' +
		'     [?element "entry" [?attr "path" "order-pipeline.cx"] [\$io:read-file "${dir}/order-pipeline.cx"]])],\n' +
		'  [\$published \$s \$kp "twin"\n' +
		'    ([?element "entry" [?attr "path" "alpha.feature.cxd"] [\$io:read-file "${dir}/alpha.feature.cxd"]],\n' +
		'     [?element "entry" [?attr "path" "beta.feature.cxd"] [\$io:read-file "${dir}/beta.feature.cxd"]],\n' +
		'     [?element "entry" [?attr "path" "twin.cx"] [\$io:read-file "${dir}/twin.cx"]])])]\n'
}

// fd_authored_doc: the deployment names the two PACKAGES, and grants the
// operator agent one verb of each feature they carry; `extra` adds grants.
fn fd_authored_doc(name string, extra string) string {
	return '[xap name=${name}
  [roles [role name=operator rank=1]]
  [features
    [feature name=order-pipeline package=order-pipeline]
    [feature name=twin package=twin]]
  [agents
    [agent name=op
      [capability feature=order-events verb=publish]
      [capability feature=alpha verb=ping]
      [capability feature=beta verb=pong]${extra}]]]'
}

fn fd_install(cxbin string, tmp string, reg string, name string, extra string) string {
	authored := xf_write(tmp, '${name}.authored.cxd', fd_authored_doc(name, extra))
	prog := xf_write(tmp, '${name}.install.cx', "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-platform/store' as=store]\n" +
		"[?lib 'cx-stdlib/io' as=io]\n" +
		'[?let [= \$s [\$store:open "file://${reg}"]]\n' +
		' [= \$x0 [\$first [?for [in \$e [\$cx:parse [\$io:read-file "${authored}"]]//xap] [yield \$e]]]]\n' +
		' [= \$pubs {\'*\': [\$xap:pkg-fetch \$s "order-pipeline@1.0.0"]/publisher@did}]\n' +
		' [= \$i1 [\$xap:pkg-install \$x0 \$s "order-pipeline@1.0.0" {publishers: \$pubs}]]\n' +
		' [= \$i2 [\$xap:pkg-install \$i1 \$s "twin@1.0.0" {publishers: \$pubs}]]\n' +
		' [\$first [?for [in \$e \$i2//xap] [yield \$e]]]]\n')
	res := os.execute('${cxbin} --allow-read --allow-write --allow-env ${prog}')
	assert res.exit_code == 0, 'pkg-install of the authored deployment failed: ${res.output}'
	doc := res.output.trim_space()
	assert doc.count('manifest=') == 2, 'pkg-install did not pin both package rows: ${doc}'
	return xf_write(tmp, '${name}.xap.cxd', doc)
}

fn fd_act(port int, verb string, field string) string {
	resp := http.post('http://127.0.0.1:${port}/intent', "[event actor='agent:op' [do '${verb}' [${field} 'o-1']]]") or {
		return 'POST-FAILED: ${err}'
	}
	return resp.body
}

// fd_neg_host_prog boots the deployment and prints a refused boot as one line
// — the code and each listed refusal's feature and code — the shape the
// connector scenarios' host.cx prints (KIT4-3).
fn fd_neg_host_prog(port int, xap_path string) string {
	return "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-platform/store' as=store]\n" +
		"[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/env' as=env]\n[?lib 'cx-stdlib/format' as=format]\n" +
		'[?let [= \$x [\$first [?for [in \$e [\$cx:parse [\$io:read-file "${xap_path}"]]//xap] [yield \$e]]]]\n' +
		' [= \$rt [\$xap:host \$x {url: "http://127.0.0.1:${port}" store: [\$store:open "mem://"]}]]\n' +
		' [?match \$rt\n' +
		'   [case [err] [?do [\$env:write-line [\$format:canonical [boot refused=[\$string \$rt@code]\n' +
		'      [?splice [?for [in \$r \$rt/refusal] [yield [refusal feature=[\$string \$r@feature] code=[\$string \$r@code]]]]]]]] [\$env:exit 1]]]\n' +
		'   [else [boot answered=[\$name \$rt]]]]]\n'
}

fn test_xap_host_dispatches_a_verb_through_the_feature_package_map() {
	cxbin := xf_cx_binary()
	port := xf_pick_port()
	tmp := os.join_path(os.temp_dir(), 'cx-xap-fdisp1-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir ${tmp}: ${err}') }
	defer {
		os.rmdir_all(tmp) or {}
	}
	reg := os.join_path(tmp, 'registry')
	os.mkdir_all(reg) or { panic('mkdir ${reg}: ${err}') }
	xf_write(tmp, 'order-events.feature.cxd', fd_events_spec)
	xf_write(tmp, 'alpha.feature.cxd', fd_alpha_spec)
	xf_write(tmp, 'beta.feature.cxd', fd_beta_spec)
	xf_write(tmp, 'order-pipeline.cx', fd_module('order-pipeline'))
	xf_write(tmp, 'twin.cx', fd_module('twin'))
	pub_prog := xf_write(tmp, 'publish.cx', fd_publish_prog(tmp, reg))
	pres := os.execute('${cxbin} --allow-read --allow-write --allow-random ${pub_prog}')
	assert pres.exit_code == 0, 'publish failed (${pres.exit_code}): ${pres.output}'
	assert !pres.output.contains('[err'), 'publish refused a package: ${pres.output}'

	os.setenv('CX_REGISTRY', 'file://${reg}', true)
	defer {
		os.unsetenv('CX_REGISTRY')
	}

	// ── the NEGATIVE deployment: two grants over features no package declares
	neg_path := fd_install(cxbin, tmp, reg, 'fdisp-undeclared',
		'\n      [capability feature=order-pipeline verb=publish]\n      [capability feature=gamma verb=ping]')
	neg_prog := xf_write(tmp, 'neghost.cx', fd_neg_host_prog(port, neg_path))
	nlog := os.join_path(tmp, 'neghost.log')
	mut nproc := xf_process(cxbin, ['--allow-read', '--allow-write', '--allow-net=127.0.0.1:${port}',
		'--allow-env', neg_prog], nlog)
	mut exited := false
	for _ in 0 .. 150 {
		time.sleep(100 * time.millisecond)
		if !nproc.is_alive() {
			exited = true
			break
		}
	}
	if !exited {
		nproc.signal_kill()
	}
	nproc.wait()
	nout := os.read_file(nlog) or { '' }
	assert exited, 'a deployment granting verbs whose feature no package declares booted and served: ${nout}'
	assert nout.contains('CXER4906'), 'the boot refusal is not the unfulfilled-feature code: ${nout}'
	assert nout.contains("refusal feature=order-pipeline") && nout.contains('refusal feature=gamma'), 'every grant over an undeclared feature must be LISTED as a [refusal feature=] child: ${nout}'
	assert !nout.contains('refusal feature=order-events') && !nout.contains('refusal feature=alpha'), 'a declared feature was refused: ${nout}'

	// ── the POSITIVE deployment boots and dispatches through the map ─────────
	xap_path := fd_install(cxbin, tmp, reg, 'fdisp', '')
	host_prog := xf_write(tmp, 'host.cx', xf_host_prog(port, xap_path))
	hlog := os.join_path(tmp, 'host.log')
	mut proc := xf_process(cxbin, ['--allow-read', '--allow-write', '--allow-net=127.0.0.1:${port}',
		'--allow-env', host_prog], hlog)
	defer {
		proc.signal_kill()
	}
	mut up := false
	for _ in 0 .. 100 {
		time.sleep(100 * time.millisecond)
		g := xf_get(port, '/grammar')
		if g.contains('bare-terms') {
			up = true
			break
		}
	}
	if !up {
		panic('host never came up: ${os.read_file(hlog) or { '' }}')
	}
	gram := xf_get(port, '/grammar')
	assert gram.contains('order-events/publish'), 'the served grammar is missing order-pipeline\'s feature verb: ${gram}'
	assert gram.contains('alpha/ping') && gram.contains('beta/pong'), 'BOTH features of the two-feature package must compose (KIT4-2): ${gram}'
	feats := xf_get(port, '/features')
	assert feats.contains('name=order-events') && feats.contains('name=alpha') && feats.contains('name=beta'), '/features must list the FEATURES the packages carry: ${feats}'
	ro := xf_get(port, '/surface/order-events')
	assert ro.contains('served-by=order-pipeline'), 'GET /surface/order-events did not reach the readout of the package carrying the feature: ${ro}'
	a1 := fd_act(port, 'order-events/publish', 'order')
	assert a1.contains('dispatched-to-order-pipeline:order-events/publish'), 'an act on order-events/publish did not reach order-pipeline.cx\'s apply: ${a1}\n---\n${os.read_file(hlog) or { '' }}'
	a2 := fd_act(port, 'alpha/ping', 'at')
	assert a2.contains('dispatched-to-twin:alpha/ping'), 'an act on the first feature of the two-feature package did not reach twin.cx\'s apply: ${a2}'
	a3 := fd_act(port, 'beta/pong', 'at')
	assert a3.contains('dispatched-to-twin:beta/pong'), 'an act on the SECOND feature of the two-feature package did not reach twin.cx\'s apply (KIT4-2): ${a3}'
}
