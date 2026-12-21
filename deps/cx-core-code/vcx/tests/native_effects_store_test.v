module main

import os
import testenv

// native_effects_store_test.v — the store client builds natively with no
// walker fallback (cx-private#2048, family B of the effects design,
// cx-private#1934 issuecomment-6905965808). The program is
// cx-platform-reference's store-compare/arm-cx.cx as it stands at 3fc5d32
// (testdata/native_effects_store/arm-cx.cx): `open-store`, `op` and `load`
// are impure, their values are documents ($cx:parse) and a store handle,
// and the top level drives them. Against a `cx store-serve` the test starts,
// every row (load, write, read, path, phrase, near, geo) built with
// `cx build --native` gives the interpreter's answers, and the built
// executable's own run passes the fail-on-fallback check (cx-private#2045,
// CX_NATIVE_STRICT=list: at exit it names every def that ran outside native
// code; the run flag --strict is the annotation check, code.md §12.7, so the
// test sets the check by its variable) for the store client's defs. The
// check grades the built program, not the training run: under the effects
// seam an impure def runs on the walker in the training run by design (Q3
// (a), cx-private#2047) and natively only in the built program. A fall at a
// def outside the store client (the top level's str:to-int, family D) is
// listed, not graded here. The op timings (ns=) are the only field left out.
// Each row's training run (what the build runs: CX_NATIVE=sync,
// CX_NATIVE_EMIT) must also sign `op` (the only def of five parameters on
// the path): an impure def that never signs ran on the walker.
//
// Three daemons, one store each: the interpreter's rows, the training runs
// (their writes use W=7), the built executables' rows in the interpreter's
// order, so each row reads the same store state.

const nes_rows = ['load', 'write', 'read', 'path', 'phrase', 'near', 'geo']

const nes_docs = 2000

const nes_grants = '--allow-env --allow-read --allow-net=127.0.0.1 --allow-clock --allow-subprocess'

struct NesDaemon {
	port int
mut:
	p &os.Process
}

fn nes_sh(cmd string) os.Result {
	return os.execute(cmd)
}

// nes_corpus writes docs.cxl in the shape of the store-compare corpus: ids
// d0000001.., a status child (one in three held), lat/lon attributes (some in
// the geo box), a body with the phrase and proximity terms on some documents
fn nes_corpus(dir string) {
	mut lines := []string{}
	for i in 1 .. nes_docs + 1 {
		id := 'd${i:07}'
		lat := f64((i * 37) % 180) - 90.0 + 0.5
		lon := f64((i * 53) % 360) - 180.0 + 0.25
		status := if i % 3 == 0 { 'held' } else { 'open' }
		mut body := 'ember fjord grove heath inlet'
		if i % 5 == 0 {
			body += ' the quick brown fox'
		}
		if i % 7 == 0 {
			body += ' harbor by the lantern'
		}
		lines << '[doc id=${id} lat=${lat:.3f} lon=${lon:.3f} [status ${status}] [title \x27amber basin\x27] [body \x27${body}\x27] [t s=${id} p=cites o=d0000001]]'
	}
	os.write_file(os.join_path(dir, 'docs.cxl'), lines.join('\n') + '\n') or { panic(err) }
}

fn nes_did(cx string, dir string, id string) string {
	seed := os.join_path(dir, '${id}.seed')
	r :=
		nes_sh('${os.quoted_path(cx)} store-mint-principal --id ${id} --seed-file ${os.quoted_path(seed)} --for identity')
	assert r.exit_code == 0, r.output
	i := r.output.index('did=did:key:') or { panic('no did in ${r.output}') }
	mut did := r.output[i + 4..]
	for j, c in did {
		if !(c.is_letter() || c.is_digit() || c == `:`) {
			did = did[..j]
			break
		}
	}
	return did
}

fn nes_up(cx string, dir string, tag string, port int, sdid string) NesDaemon {
	cfg := os.join_path(dir, 'serve-${tag}.cx')
	st := os.join_path(dir, 'st-${tag}')
	os.write_file(cfg, '[cxstore-service
  [bind addr="127.0.0.1:${port}"]
  [stores [store name="t" url="file://${st}" ft-index=true range-index="//doc/status //doc/@lat //doc/@lon" durability="background" flush-interval-ms="100"]]
  [xsp enabled=true addr="127.0.0.1:${
		port + 1}"
    [identity did="${sdid}" seed-env="CX_XSP_SEED_SERVER"]
    [policy mode=floor floor="guest"]]]
') or {
		panic(err)
	}
	seed := os.read_file(os.join_path(dir, 'server.seed')) or { panic(err) }
	mut p := os.new_process('/bin/sh')
	p.set_args(['-c',
		'CX_XSP_SEED_SERVER=${os.quoted_path(seed.trim_space())} exec ${os.quoted_path(cx)} store-serve --config ${os.quoted_path(cfg)} --allow-all > ${os.quoted_path(os.join_path(dir,

			'serve-' + tag + '.log'))} 2>&1'])
	p.run()
	for _ in 0 .. 300 {
		if nes_sh('curl -sf http://127.0.0.1:${port}/cx-store/v1/health').exit_code == 0 {
			return NesDaemon{
				port: port
				p:    p
			}
		}
		os.sleep_ms(100)
	}
	log := os.read_file(os.join_path(dir, 'serve-${tag}.log')) or { '' }
	p.signal_kill()
	panic('store-serve ${tag} never answered health: ${log}')
}

// nes_down stops the daemon and reaps it, so the next one's ports are free
fn nes_down(mut d NesDaemon) {
	d.p.signal_term()
	d.p.wait()
	d.p.close()
}

fn nes_args(d NesDaemon, row string, w int) string {
	url := 'cx-store+xsp://127.0.0.1:${d.port + 1}/t'
	ops := match row {
		'load' { 0 }
		'write', 'read' { 3 }
		else { 2 }
	}

	return '${row} ${url} ${nes_docs} ${ops} ${w}'
}

// nes_signed: a training-run trace line that signs op (the one def of five
// parameters) — an impure def signs after the walker's first call (`train
// sign impure state`, the effects seam, cx-private#2047), a pure one after
// its first compiled answer (`train sign state`)
fn nes_signed(l string) bool {
	return (l.contains('train sign state') || l.contains('train sign impure state'))
		&& l.ends_with('nparam 5')
}

// nes_b_def: a def of the store client (family B) — arm-cx.cx's own defs and
// the store, full-text and document calls they make
fn nes_b_def(name string) bool {
	return name in ['open-store', 'op', 'load', 'id'] || name.starts_with('store:')
		|| name.starts_with('ft:') || name.starts_with('cx:')
}

// nes_falls: the strict check's lines (`cx-native: fell back at DEF (called
// at L:C): why`) of a built executable's run, split into the store client's
// defs and the rest
fn nes_falls(out string) ([]string, []string) {
	mut b := []string{}
	mut other := []string{}
	for l in out.split_into_lines() {
		i := l.index('cx-native: fell back at ') or { continue }
		rest := l[i + 'cx-native: fell back at '.len..]
		if nes_b_def(rest.all_before(' ')) {
			b << l[i..]
		} else {
			other << l[i..]
		}
	}
	return b, other
}

// nes_answer is the printed document without its op timings
fn nes_answer(out string) string {
	lines := out.split_into_lines().filter(it.starts_with('[arm '))
	if lines.len != 1 {
		return '<no answer: ${out}>'
	}
	l := lines[0]
	i := l.index(' ns=') or { return l }
	return l[..i]
}

fn test_the_store_client_builds_natively_with_no_walker_fallback() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	if os.find_abs_path_of_executable('curl') or { '' } == '' {
		testenv.skip_lane('missing prerequisite: curl (the store daemon health probe)')
	}
	cx := testenv.cx_bin()
	if nes_sh('${os.quoted_path(cx)} store-serve --help').exit_code != 0 {
		testenv.skip_lane('missing prerequisite: this cx carries no platform store pack (cx store-serve)')
	}
	dir := os.join_path(os.temp_dir(), 'cx_nes_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		nes_sh('pkill -f ${os.quoted_path(os.join_path(dir, 'serve-'))}')
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'arm-cx.cx')
	os.cp(os.join_path(@VMODROOT, 'tests', 'testdata', 'native_effects_store', 'arm-cx.cx'), prog) or {
		panic(err)
	}
	nes_corpus(dir)
	sdid := nes_did(cx, dir, 'server')
	cdid := nes_did(cx, dir, 'client')
	cseed := (os.read_file(os.join_path(dir, 'client.seed')) or { panic(err) }).trim_space()
	env := 'HOME=${os.quoted_path(dir)} XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir, '.cache'))} CX_COMPARE_DID=${cdid} CX_XSP_SEED_CLIENT=${os.quoted_path(cseed)} CX_COMPARE_DIR=${os.quoted_path(dir)}'
	base := 47900 + (os.getpid() % 40) * 10
	cd := 'cd ${os.quoted_path(dir)} &&'
	// the interpreter's answers
	mut want := map[string]string{}
	mut d1 := nes_up(cx, dir, 'walker', base, sdid)
	for row in nes_rows {
		r := nes_sh('${cd} env ${env} CX_NATIVE=0 ${os.quoted_path(cx)} ${nes_grants} arm-cx.cx ${nes_args(d1,
			row, 1)}')
		assert r.exit_code == 0, 'interpreter ${row}: ${r.output}'
		want[row] = nes_answer(r.output)
	}
	nes_down(mut d1)
	assert want['load'] == '[arm engine=cx row=load ops=1 hits=${nes_docs}', want['load']
	// the strict native builds, trained against their own daemon
	mut d2 := nes_up(cx, dir, 'train', base + 4, sdid)
	mut fell := []string{}
	for row in nes_rows {
		out := os.join_path(dir, 'arm-${row}')
		emit := os.join_path(dir, 'emit-${row}')
		t := nes_sh('${cd} env ${env} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit)} CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} ${nes_grants} arm-cx.cx ${nes_args(d2,
			row, 7)}')
		if t.exit_code != 0 {
			fell << '${row}: training run exit ${t.exit_code}: ${t.output.trim_space()}'
		} else if row != 'load' && !t.output.split_into_lines().any(nes_signed(it)) {
			fell << '${row}: op (impure) never signed in the training run: it ran on the walker'
		}
		b := nes_sh('${cd} env ${env} ${os.quoted_path(cx)} build --native ${nes_grants} arm-cx.cx -o ${os.quoted_path(out)} -- ${nes_args(d2,
			row, 7)}')
		if b.exit_code != 0 {
			fell << '${row}: build exit ${b.exit_code}: ${b.output.trim_space()}'
		}
	}
	nes_down(mut d2)
	assert fell.len == 0, 'the store client did not build:\n${fell.join('\n')}'
	// the built executables under the strict check, the interpreter's order,
	// a fresh store
	mut d3 := nes_up(cx, dir, 'out', base + 8, sdid)
	for row in nes_rows {
		r := nes_sh('${cd} env ${env} CX_NATIVE_STRICT=list ${os.quoted_path(os.join_path(dir,
			'arm-' + row))} ${nes_args(d3, row, 1)}')
		bf, other := nes_falls(r.output)
		for l in other {
			println('built ${row}, outside the store client (not graded here): ${l}')
		}
		for l in bf {
			fell << 'built ${row}: ${l}'
		}
		assert r.exit_code == 0 || (r.exit_code == 3 && bf.len + other.len > 0), 'built ${row}: ${r.output}'
		assert nes_answer(r.output) == want[row], 'built ${row}: ${r.output} vs the interpreter ${want[row]}'
	}
	nes_down(mut d3)
	assert fell.len == 0, 'the store client did not run fully native:\n${fell.join('\n')}'
}
