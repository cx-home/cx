module main

import net
import os
import testenv
import time

// either_spelling (cx-platform-xap#10): the canonical serializer prints an
// atom-like text BARE (canonical.md §2.3) where it once quoted it, so an
// assert on a printed image accepts the value quoted or bare — the shape
// #1689 gave xap_umbrella_test.v's probe asserts. Only the quotes move; every
// other byte of the expected image is still asserted.
fn either_spelling(s string, quoted string) bool {
	return s.contains(quoted) || s.contains(quoted.replace("'", ''))
}

// xap_surface_routes_test.v — #1267: the served bridge's application/cx leg
// reaches EVERY pane, not only the first.
//
// The defect this pins: a served runtime had one data route, `GET /surface`,
// and it answered the first declared surface however many were served; every
// other pane was reachable as text/html alone, because `GET /<component>` and
// `POST /intent/<verb>` ignored `Accept` outright. A surface runtime in its
// own process (xap.md §16.1) therefore had to parse HTML back into rows to
// read any pane but the first — the one thing the split process exists to
// avoid, and the §2.5 agent parity every render is supposed to carry.
//
// Two components with views are served. The table asserted here is the
// issue's: the named-surface route selects, an unknown name 404s naming the
// surface, `Accept: application/cx` answers the pane's view tree on the
// component route and on the intent route, and text/html stays the default
// of both when Accept asks for no such thing.

fn cx_binary() string {
	return testenv.cx_bin()
}

fn curl(args string) string {
	r := os.execute('curl -s --max-time 3 ${args}')
	return r.output
}

// xap_routes_port (cx-platform-xap#41): a port the kernel just handed out
// on 127.0.0.1:0, so it was FREE when it was picked; the listener is closed
// before the served program binds it. It once answered 28100 + slot * 120 +
// a salt, unprobed, inside the 28100-28419 band store_group_test.v in
// cx-platform-store also uses, and went red as 'never bound' whenever another
// process held the port. The kernel's ephemeral range lies outside every
// fixed test band. `slot` only names the caller.
fn xap_routes_port(slot int) int {
	for _ in 0 .. 20 {
		mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { continue }
		a := l.addr() or {
			l.close() or {}
			continue
		}
		l.close() or {}
		p := a.port() or { continue }
		if p > 0 {
			return int(p)
		}
	}
	panic('xap_routes_port(${slot}): the kernel handed out no free loopback port')
}

// served_output is the served program's own output, quoted in a 'never
// bound' assertion so the failure names its reason (cx-platform-xap#41: an
// E_XAP_SERVE_FAILED bind error read as a bare timeout).
fn served_output(path string) string {
	return os.read_file(path) or { '(no output file ${path})' }
}

// two_pane_program writes the two-component server this file's tests boot:
// `alpha` bound to /alpha and `beta` bound to /beta, each with a view over
// its own slice and its own declared verb, each pre-loaded with one record
// so a pane that answered the WRONG surface is visible in the assertion.
fn two_pane_program(path string, port int) {
	os.write_file(path, '[?lib \'cx-platform/xap\' as=xap]\n' +
		'[\$xap:component alpha\n' +
		'  {bind: "/alpha"\n' +
		'   emits: ([do :add-alpha [note :string]])\n' +
		'   view: [?fn (\$rs)\n' +
		'           [panel [list [?for [in \$r \$rs] [yield [item \$r/note]]]]\n' +
		'                  [control :add-alpha [label "Add alpha"] [input :note]]]]\n' +
		'   working-panel: :none}]\n' +
		'[\$xap:component beta\n' +
		'  {bind: "/beta"\n' +
		'   emits: ([do :add-beta [note :string]])\n' +
		'   view: [?fn (\$rs)\n' +
		'           [panel [list [?for [in \$r \$rs] [yield [item \$r/note]]]]\n' +
		'                  [control :add-beta [label "Add beta"] [input :note]]]]\n' +
		'   working-panel: :none}]\n' +
		'[?let [= \$rt [\$xap:run {tenant: "demo" components: (alpha, beta)}]]\n' +
		'[?let [= \$a [\$xap:emit \$rt [do :add-alpha [note "alpha-one"]]]]\n' +
		'[?let [= \$b [\$xap:emit \$rt [do :add-beta [note "beta-one"]]]]\n' +
		'  [\$xap:serve "http://127.0.0.1:${port}" {runtime: \$rt}]]]]\n') or { panic(err) }
}

fn await_bind(port int) bool {
	for _ in 0 .. 30 {
		if curl('-o /dev/null -w "%{http_code}" http://127.0.0.1:${port}/surface') == '200' {
			return true
		}
		time.sleep(100 * time.millisecond)
	}
	return false
}

// #1267 part 1: GET /surface/<name> SELECTS one served surface as
// application/cx, and GET /surface keeps answering the first declared one.
fn test_xap_named_surface_route() {
	if os.execute('which curl').exit_code != 0 {
		eprintln('SKIP: curl not available')
		return
	}
	port := xap_routes_port(0)
	prog := os.join_path(os.temp_dir(), 'cx_xap_routes_named_${port}.cx')
	two_pane_program(prog, port)
	out := '/tmp/cx-xap-routes-named.${port}.out'
	pid_s := os.execute('${cx_binary()} --allow-net ${prog} >${out} 2>&1 & echo \$!')
	pid := pid_s.output.trim_space().int()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	assert await_bind(port), 'xap serve never bound on ${port}: ' + served_output(out)

	// unchanged: the undecorated data route is the FIRST declared surface.
	first := curl('http://127.0.0.1:${port}/surface').trim_space()
	assert first.contains('surface name=alpha'), 'GET /surface must answer the first declared surface: ${first}'
	assert either_spelling(first, "[item 'alpha-one']"), 'GET /surface lost the first surface\'s fold: ${first}'

	// the named route selects — including the surface /surface never reaches.
	a := curl('http://127.0.0.1:${port}/surface/alpha').trim_space()
	assert a.contains('surface name=alpha') && either_spelling(a, "[item 'alpha-one']"), 'GET /surface/alpha wrong: ${a}'
	assert !a.contains('beta-one'), 'GET /surface/alpha leaked the other surface: ${a}'

	b := curl('http://127.0.0.1:${port}/surface/beta').trim_space()
	assert b.contains('surface name=beta'), 'GET /surface/beta did not select the named surface: ${b}'
	assert either_spelling(b, "[item 'beta-one']"), 'GET /surface/beta did not carry its own fold: ${b}'
	assert !b.contains('alpha-one'), 'GET /surface/beta answered the first surface: ${b}'

	// it is the data leg, whatever the client's Accept says it prefers.
	ctype := curl('-o /dev/null -w "%{content_type}" http://127.0.0.1:${port}/surface/beta')
	assert ctype.contains('application/cx'), 'the named surface route must serve application/cx: ${ctype}'

	// an unknown name is a 404 that NAMES the surface — the route resolves a
	// surface resource, so a miss is never the generic not-found.
	code := curl('-o /dev/null -w "%{http_code}" http://127.0.0.1:${port}/surface/nope')
	assert code == '404', 'an unknown surface name must 404: ${code}'
	miss := curl('http://127.0.0.1:${port}/surface/nope')
	assert miss.contains('nope'), 'the 404 must name the surface asked for: ${miss}'
}

// #1267 part 2: `Accept: application/cx` answers the pane's VIEW TREE on the
// component route and on the intent route; text/html stays the default of
// both when the client asks for no such thing.
fn test_xap_component_and_intent_negotiate_cx() {
	if os.execute('which curl').exit_code != 0 {
		eprintln('SKIP: curl not available')
		return
	}
	port := xap_routes_port(1)
	prog := os.join_path(os.temp_dir(), 'cx_xap_routes_accept_${port}.cx')
	two_pane_program(prog, port)
	out := '/tmp/cx-xap-routes-accept.${port}.out'
	pid_s := os.execute('${cx_binary()} --allow-net ${prog} >${out} 2>&1 & echo \$!')
	pid := pid_s.output.trim_space().int()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	assert await_bind(port), 'xap serve never bound on ${port}: ' + served_output(out)

	// GET /<component> as DATA: the pane's own [panel …] tree.
	pane := curl('-H "Accept: application/cx" http://127.0.0.1:${port}/beta').trim_space()
	assert pane.starts_with('[panel'), 'GET /<component> with Accept application/cx must answer the view tree: ${pane}'
	assert either_spelling(pane, "[item 'beta-one']"), 'the pane data lost its own fold: ${pane}'
	assert !pane.contains('<main'), 'the data leg must not serialize HTML: ${pane}'
	pane_ct := curl('-o /dev/null -w "%{content_type}" -H "Accept: application/cx" http://127.0.0.1:${port}/beta')
	assert pane_ct.contains('application/cx'), 'the negotiated pane must carry the cx type: ${pane_ct}'

	// text/html is still the default: no Accept, and a browser's wildcard.
	html := curl('http://127.0.0.1:${port}/beta')
	assert html.contains('<main id="beta-panel">'), 'the hypermedia fragment regressed: ${html}'
	wild := curl('-H "Accept: */*" http://127.0.0.1:${port}/beta')
	assert wild.contains('<main id="beta-panel">'), 'a wildcard Accept is not a request for data: ${wild}'

	// POST /intent/<verb> as DATA: the re-rendered pane, as the view tree.
	frag := curl('-X POST -H "Accept: application/cx" http://127.0.0.1:${port}/intent/add-beta -d "note=beta-two"').trim_space()
	assert frag.starts_with('[panel'), 'POST /intent/<verb> with Accept application/cx must answer data: ${frag}'
	assert either_spelling(frag, "[item 'beta-one']") && either_spelling(frag, "[item 'beta-two']"), 'the committed act is not in the re-rendered pane: ${frag}'
	frag_ct := curl('-o /dev/null -w "%{content_type}" -X POST -H "Accept: application/cx" http://127.0.0.1:${port}/intent/add-beta -d "note=beta-three"')
	assert frag_ct.contains('application/cx'), 'the negotiated intent answer must carry the cx type: ${frag_ct}'

	// and the html leg of the SAME route is untouched.
	hfrag := curl('-X POST http://127.0.0.1:${port}/intent/add-beta -d "note=beta-four"')
	assert hfrag.contains('<main id="beta-panel">'), 'the hypermedia intent answer regressed: ${hfrag}'
	assert hfrag.contains('<li>beta-four</li>'), 'the hypermedia intent answer lost its commit: ${hfrag}'

	// every commit above folded into the named surface too — one fold, two
	// media, and the alpha pane never moved.
	sb := curl('http://127.0.0.1:${port}/surface/beta')
	assert either_spelling(sb, "[item 'beta-four']"), 'the fold did not reach the named surface: ${sb}'
	sa := curl('http://127.0.0.1:${port}/surface/alpha')
	assert !sa.contains('beta-'), 'a beta act reached the alpha surface: ${sa}'
}

// cx-platform-xap#28: a runtime that DECLARES a multi-panel surface serves it
// whole. `surfaces:` was a run option nothing read, so `GET /surface` and the
// first `/events` frame answered the first registered component's view only
// (the real-time social reference's five panels came back as `feed`). The
// declared surface `both` places alpha then beta: the data routes answer it
// with both panels in that order, `GET /surface/both` selects it by name, and
// a component name still selects that one pane (#1267).
fn declared_surface_program(path string, port int) {
	two_pane_program(path, port)
	src := os.read_file(path) or { panic(err) }
	os.write_file(path, src.replace('components: (alpha, beta)}',
		'components: (alpha, beta) surfaces: ([\$xap:surface "both" [panels [\$xap:panel alpha {}] [\$xap:panel beta {}]]])}')) or {
		panic(err)
	}
}

fn test_xap_declared_surface_renders_every_panel() {
	if os.execute('which curl').exit_code != 0 {
		eprintln('SKIP: curl not available')
		return
	}
	port := xap_routes_port(2)
	prog := os.join_path(os.temp_dir(), 'cx_xap_routes_declared_${port}.cx')
	out := '/tmp/cx-xap-routes-declared.${port}.out'
	declared_surface_program(prog, port)
	pid_s := os.execute('${cx_binary()} --allow-net ${prog} >${out} 2>&1 & echo \$!')
	pid := pid_s.output.trim_space().int()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	assert await_bind(port), 'xap serve never bound on ${port}: ' + served_output(out)

	s := curl('http://127.0.0.1:${port}/surface').trim_space()
	assert s.contains('surface name=both'), 'GET /surface must answer the declared surface: ${s}'
	ia := s.index("alpha-one") or { -1 }
	ib := s.index("beta-one") or { -1 }
	assert ia >= 0 && ib >= 0, 'GET /surface must carry every declared panel: ${s}'
	assert ia < ib, 'the panels must come in declaration order: ${s}'

	named := curl('http://127.0.0.1:${port}/surface/both').trim_space()
	assert named == s, 'GET /surface/both must select the declared surface: ${named}'

	pane := curl('http://127.0.0.1:${port}/surface/beta').trim_space()
	assert pane.contains('surface name=beta') && !pane.contains('alpha-one'), 'a component name still selects one pane: ${pane}'

	// the first /events frame is the same declared surface.
	ev := curl('-N --max-time 2 http://127.0.0.1:${port}/events')
	assert ev.contains('surface name=both') && ev.contains('alpha-one') && ev.contains('beta-one'), 'the first /events frame must carry the declared surface: ${ev}'
}

// cx-platform-xap#41: the port helper hands out a port that was FREE when it
// was picked, outside every fixed test band. It once returned 28100 + slot *
// 120 + salt unprobed, and the merge gates of TRAIN 522 and TRAIN 539 went
// red with 'xap serve never bound on 28302' while a leftover store server
// held that port (store_group_test.v in cx-platform-store uses the same
// 28100-28419 band). This case holds NO port of a shared band (a held band
// turns the neighbours' binds red): it holds one listener on a port the
// helper answered, and every later answer must be another port, outside
// 28100-28459, and bindable when it is answered.
fn test_xap_routes_port_answers_a_free_port_outside_the_band() {
	held := xap_routes_port(0)
	mut l := net.listen_tcp(.ip, '127.0.0.1:${held}') or {
		panic('xap_routes_port answered ${held}, which could not be bound: ${err}')
	}
	defer {
		l.close() or {}
	}
	for i in 0 .. 50 {
		p := xap_routes_port(i % 3)
		assert p < 28100 || p > 28459, 'xap_routes_port answered ${p}, inside the 28100-28459 band other tests and leftover servers use'
		assert p != held, 'xap_routes_port answered ${p}, a port this test holds a listener on'
		mut probe := net.listen_tcp(.ip, '127.0.0.1:${p}') or {
			assert false, 'xap_routes_port answered ${p}, which was not free: ${err}'
			continue
		}
		probe.close() or {}
	}
}

// cx-platform-xap#41 part 3: a bind that fails is NAMED. A served program
// whose port another listener holds prints E_XAP_SERVE_FAILED with the bind
// error, and served_output — what every 'never bound' assertion above quotes
// — carries that line, so the failure reads as its reason, not a timeout.
fn test_xap_failed_bind_output_names_its_reason() {
	port := xap_routes_port(3)
	mut l := net.listen_tcp(.ip, '127.0.0.1:${port}') or { panic(err) }
	defer {
		l.close() or {}
	}
	prog := os.join_path(os.temp_dir(), 'cx_xap_routes_taken_${port}.cx')
	two_pane_program(prog, port)
	out := '/tmp/cx-xap-routes-taken.${port}.out'
	r := os.execute('${cx_binary()} --allow-net ${prog} >${out} 2>&1')
	got := served_output(out)
	assert r.exit_code != 0, 'a served program on a held port must not run: ${got}'
	assert got.contains('E_XAP_SERVE_FAILED') && got.contains('127.0.0.1:${port}'), 'the served program must name its failed bind: ${got}'
}
