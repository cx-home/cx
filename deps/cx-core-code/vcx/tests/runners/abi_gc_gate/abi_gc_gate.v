module main

import os
import dl
import time

// ABI GC-liveness gate (remediation R3.8 discovery, 2026-08-07).
//
// Pins the defect class where a libcx-shaped SHARED artifact runs with its
// collector disabled: V only emitted `vgc_init()` (which sets
// `gc_enabled=1`) in generated C main() paths, so a dlopen'd/linked libcx
// built with `-gc e` NEVER collected — unbounded heap growth in every
// embedder, plus a pathological empty-pool span scan that made large ABI
// parses ~75x slower than the same code in the cx binary. The fix emits
// `vgc_init()` in the shared library's `_vinit_caller` load constructor
// (and the no-main export path), mirroring the Boehm init that was already
// there.
//
// Mechanics: the parent re-execs ITSELF (--child) with VGC_GCTRACE=1 so the
// artifact's vgc pacer trace goes to a captured stderr. The child dlopens
// ONE artifact and churns well past the default pacer goal (~21 MB) through
// cx_canonical. If the artifact carries vgc (detected via `nm` for the
// local vgc symbols — dev-shape artifacts are unstripped), at least one
// `[gc N]` trace line MUST appear; none means the collector is disabled in
// exactly the shipped-defect way. Non-vgc artifacts (CX_GC='-gc boehm'
// override) skip loudly — this lane pins the vgc wiring, not Boehm's.
//
// Usage: abi_gc_gate <libcx path>          (parent / gate mode)
//        abi_gc_gate --self-test           (the capture drains both streams, #53)
//        abi_gc_gate --child <libcx path>  (churn worker, internal)

type FnInit = fn () int

type FnFree = fn (&char)

type Fn1 = fn (&char, &&char) &char

const churn_iterations = 40

fn child(lib_path string) {
	h := dl.open_opt(lib_path, dl.rtld_now) or { panic('cannot dlopen ${lib_path}: ${err}') }
	init := unsafe { FnInit(dl.sym_opt(h, 'cx_init') or { panic('missing cx_init') }) }
	init()
	free_fn := unsafe { FnFree(dl.sym_opt(h, 'cx_free') or { panic('missing cx_free') }) }
	canon := unsafe { Fn1(dl.sym_opt(h, 'cx_canonical') or { panic('missing cx_canonical') }) }
	// ~200 KB document; the parse tree churns a few MB per iteration, so
	// churn_iterations crosses the default pacer goal many times over.
	mut cells := []string{cap: 50002}
	cells << '[d'
	for i in 0 .. 50000 {
		cells << i.str()
	}
	cells << ']'
	doc := cells.join(' ')
	for _ in 0 .. churn_iterations {
		mut e := &char(unsafe { nil })
		res := canon(doc.str, &e)
		if isnil(res) {
			msg := if isnil(e) { '' } else { unsafe { cstring_to_vstring(e) } }
			panic('cx_canonical failed in churn loop: ${msg}')
		}
		free_fn(res)
	}
	println('child done: ${churn_iterations} iterations over ${doc.len}-byte doc')
}

fn artifact_carries_vgc(lib_path string) bool {
	res := os.execute('nm ${os.quoted_path(lib_path)}')
	if res.exit_code != 0 {
		eprintln('abi_gc_gate: nm failed on ${lib_path} (rc=${res.exit_code}) — cannot type the artifact')
		exit(2)
	}
	return res.output.contains('vgc_gc_start')
}

// Child is one run of this executable as a child (--child / --child-flood):
// its exit code and both streams, read back whole.
struct Child {
	code int
	out  string
	err  string
}

// run_child runs this executable with args under env and answers both of its
// streams. Neither is a pipe: the child points its stdout and stderr at two
// files the parent names (child_streams_to_files), and the parent reads them
// after the child exits. A child that wrote one pipe full while the parent
// blocked reading the other deadlocked here (cx-core-code#53); a file never
// fills, so there is no order to get wrong.
fn run_child(args []string, env map[string]string) Child {
	dir := os.join_path(os.temp_dir(), 'abi_gc_gate_${os.getpid()}_${time.now().unix_nano()}')
	os.mkdir_all(dir) or {
		eprintln('abi-gc-gate: cannot make ${dir}: ${err}')
		exit(2)
	}
	defer {
		os.rmdir_all(dir) or {}
	}
	out_path := os.join_path(dir, 'child.out')
	err_path := os.join_path(dir, 'child.err')
	mut e := env.clone()
	e['ABI_GC_GATE_OUT'] = out_path
	e['ABI_GC_GATE_ERR'] = err_path
	mut pr := os.new_process(os.executable())
	pr.set_args(args)
	pr.set_environment(e)
	pr.run()
	pr.wait()
	return Child{
		code: pr.code
		out:  os.read_file(out_path) or { '' }
		err:  os.read_file(err_path) or { '' }
	}
}

// child_streams_to_files points this child's fd 1 and fd 2 at the files its
// parent named, before anything is written (run_child).
fn child_streams_to_files() {
	for fd, key in {
		1: 'ABI_GC_GATE_OUT'
		2: 'ABI_GC_GATE_ERR'
	} {
		path := os.getenv(key)
		if path == '' {
			eprintln('abi-gc-gate: child run without ${key} (run_child sets it)')
			exit(2)
		}
		f := os.create(path) or {
			eprintln('abi-gc-gate: cannot create ${path}: ${err}')
			exit(2)
		}
		if C.dup2(f.fd, fd) < 0 {
			eprintln('abi-gc-gate: dup2 onto fd ${fd} failed')
			exit(2)
		}
	}
}

// flood_bytes is well past any pipe buffer (macOS 16-64 KB): the shape of a
// `[gc N]` trace from a churn that collected many times under load.
const flood_bytes = 1048576

// child_flood writes flood_bytes to stderr BEFORE a single stdout line, as the
// churn child does with VGC_GCTRACE=1 — the order that deadlocked #53.
fn child_flood() {
	line := '[gc 0] flood line for the abi-gc-gate self-test (cx-core-code#53)\n'
	mut n := 0
	for n < flood_bytes {
		eprint(line)
		n += line.len
	}
	println('child-flood done: ${n} bytes on stderr')
}

// self_test holds run_child to draining both streams: the flood child must be
// read whole within the deadline, or the gate refuses with the deadlock named.
fn self_test() {
	ch := chan Child{cap: 1}
	spawn fn (ch chan Child) {
		ch <- run_child(['--child-flood'], map[string]string{})
	}(ch)
	select {
		c := <-ch {
			if c.code != 0 || !c.out.contains('child-flood done') || c.err.len < flood_bytes {
				eprintln('abi-gc-gate --self-test FAILED — the flood child answered rc=${c.code}, stdout ${c.out.len} bytes, stderr ${c.err.len} bytes (want rc=0, its done line, >= ${flood_bytes} stderr bytes)')
				exit(1)
			}
			println('abi-gc-gate --self-test OK — a child writing ${c.err.len} bytes on stderr before its stdout line is read whole (cx-core-code#53)')
		}
		60 * time.second {
			eprintln('abi-gc-gate --self-test FAILED — the capture deadlocked: a child writing ${flood_bytes} bytes on stderr before its stdout line was not read within 60 s (the parent drains one pipe while the child blocks on the other; cx-core-code#53)')
			exit(1)
		}
	}
}

fn main() {
	if os.args.len >= 2 && os.args[1] == '--child-flood' {
		child_streams_to_files()
		child_flood()
		return
	}
	if os.args.len >= 2 && os.args[1] == '--self-test' {
		self_test()
		return
	}
	if os.args.len >= 3 && os.args[1] == '--child' {
		child_streams_to_files()
		child(os.args[2])
		return
	}
	if os.args.len < 2 {
		eprintln('usage: abi_gc_gate <libcx path> | --self-test')
		exit(2)
	}
	lib_path := os.args[1]
	if !artifact_carries_vgc(lib_path) {
		println('abi-gc-gate SKIP — ${lib_path} does not carry vgc (nm: no vgc_gc_start); this lane pins the vgc shared-artifact wiring only')
		return
	}
	c := run_child(['--child', lib_path], {
		'VGC_GCTRACE': '1'
	})
	child_out := c.out
	child_err := c.err
	if c.code != 0 {
		eprintln('abi-gc-gate FAILED — churn child exited rc=${c.code}')
		eprintln(child_err)
		exit(1)
	}
	if !child_err.contains('[gc ') {
		eprintln('abi-gc-gate FAILED — ${lib_path}: collector NEVER ran in the dlopen\'d artifact (no [gc N] pacer trace across ${churn_iterations} churn iterations well past the pacer goal). This is the disabled-collector shared-artifact defect: unbounded embedder heap growth.')
		eprintln('child stdout: ${child_out.trim_space()}')
		exit(1)
	}
	n_cycles := child_err.count('[gc ')
	println('abi-gc-gate OK — ${lib_path}: collector live in the dlopen\'d artifact (${n_cycles} gc cycles during churn)')
}
