// net_min_args_sweep_test.v — https://github.com/cx-home/cx-platform-net/issues/35:
// no call of a name this pack registers ends the process. Every name with one of
// the pack's prefixes (net-, http-, ftp-, sftp-, s3-, flight-) that vcx/cxnet
// holds as a literal is called through the built cx with no arguments, with one
// argument of each kind, and with one argument fewer than its floor (the
// pack's ring2_min_args_register table, min_args.v) and than the fewest any
// call in stdlib/*.cx passes. A V panic (`array.get: index out of range`) in
// any of them fails the test with the call. A name that is no builtin answers
// E_NO_CALLABLE, an err like any other here.
//
// The calls run in batches, `[r [$is-err CALL] …]` (is-err answers before an
// err propagates, so one err does not stop the batch); a batch that does not
// answer its [r …] is split until the call that ended it stands alone. This is
// the shape of core's builtin_min_args_sweep_test.v
// (https://github.com/cx-home/cx-core-code/issues/415), over this pack's names.
//
// It also holds the table to two rules: a floor is never more than the fewest
// arguments a stdlib call passes (the stdlib's own call must never be refused),
// and a call below a floor answers CXER0100 naming the builtin and its count.
import os
import testenv

const net_sweep_vcx = os.dir(os.dir(@FILE))
const net_sweep_src = os.join_path(net_sweep_vcx, 'cxnet')
const net_sweep_stdlib = os.join_path(os.dir(net_sweep_vcx), 'stdlib')
const net_sweep_prefixes = ['net-', 'http-', 'ftp-', 'sftp-', 's3-', 'flight-']

// the argument kinds a call is made with: a string, an int, an element, a bool
const net_sweep_kinds = ['"x"', '1', '[a b=1]', 'true']

// the names https://github.com/cx-home/cx-platform-net/issues/35 found ending
// the process: each must have a floor in the table
const net_sweep_issue_names = ['http-heartbeat', 'http-send-event', 'http-sse', 'http-stream-open',
	'net-accept', 'net-accept-iter', 'net-addr-to-string', 'net-cidr-broadcast', 'net-cidr-contains',
	'net-cidr-network', 'net-cidr-parse', 'net-cidr-prefix', 'net-close', 'net-dial', 'net-dial-dtls',
	'net-dial-tcp', 'net-dial-tls', 'net-dial-udp', 'net-dial-unix', 'net-flush', 'net-ip-is-loopback',
	'net-ip-is-private', 'net-ip-parse', 'net-is-eof', 'net-is-open', 'net-listen', 'net-listen-dtls',
	'net-listen-tcp', 'net-listen-tls', 'net-listen-udp', 'net-listen-unix', 'net-local-addr',
	'net-parse-addr', 'net-peer-cert', 'net-read-all', 'net-read-all-bytes', 'net-read-bytes',
	'net-read-exact', 'net-read-line', 'net-recv', 'net-recv-from', 'net-remote-addr', 'net-resolve',
	'net-send', 'net-send-to', 'net-set-deadline', 'net-set-opt', 'net-shutdown', 'net-tls-info',
	'net-tls-wrap', 'net-write-bytes', 'net-write-line', 'net-write-string']

fn net_sweep_is_name(s string) bool {
	if s.len < 3 || !(s[0] >= `a` && s[0] <= `z`) || !s.contains('-') || s.ends_with('-')
		|| s.contains('--') {
		return false
	}
	for c in s {
		if !((c >= `a` && c <= `z`) || (c >= `0` && c <= `9`) || c == `-`) {
			return false
		}
	}
	return true
}

fn net_sweep_has_prefix(s string) bool {
	for p in net_sweep_prefixes {
		if s.starts_with(p) {
			return true
		}
	}
	return false
}

// every pack-prefixed 'a-b' literal in vcx/cxnet's native sources (not tests,
// not the wasm32 builds)
fn net_sweep_names() []string {
	mut seen := map[string]bool{}
	for f in os.ls(net_sweep_src) or { []string{} } {
		if !f.ends_with('.v') || f.ends_with('_test.v') || f.contains('_d_wasm32') {
			continue
		}
		src := os.read_file(os.join_path(net_sweep_src, f)) or { continue }
		mut i := 0
		for i < src.len {
			if src[i] != `'` {
				i++
				continue
			}
			mut j := i + 1
			for j < src.len && ((src[j] >= `a` && src[j] <= `z`) || (src[j] >= `0` && src[j] <= `9`)
				|| src[j] == `-`) {
				j++
			}
			if j < src.len && src[j] == `'` && net_sweep_is_name(src[i + 1..j])
				&& net_sweep_has_prefix(src[i + 1..j]) {
				seen[src[i + 1..j]] = true
				i = j + 1
				continue
			}
			i++
		}
	}
	mut out := seen.keys()
	out.sort()
	return out
}

// the fewest arguments any [$name …] call in stdlib/*.cx passes
fn net_sweep_stdlib_min() map[string]int {
	mut m := map[string]int{}
	for f in os.ls(net_sweep_stdlib) or { []string{} } {
		if !f.ends_with('.cx') {
			continue
		}
		t := os.read_file(os.join_path(net_sweep_stdlib, f)) or { continue }
		mut at := 0
		for {
			k := t.index_after('[\$', at) or { break }
			mut e := k + 2
			for e < t.len && ((t[e] >= `a` && t[e] <= `z`) || (t[e] >= `0` && t[e] <= `9`)
				|| t[e] == `-`) {
				e++
			}
			name := t[k + 2..e]
			at = e
			if !net_sweep_is_name(name) || e >= t.len
				|| !(t[e] == ` ` || t[e] == `\n` || t[e] == `]`) {
				continue
			}
			n := net_sweep_count_args(t, e) or { continue }
			if cur := m[name] {
				if n < cur {
					m[name] = n
				}
			} else {
				m[name] = n
			}
		}
	}
	return m
}

// the top-level items from `from` to the bracket that closes the call
fn net_sweep_count_args(t string, from int) ?int {
	mut depth := 0
	mut n := 0
	mut intok := false
	mut i := from
	for i < t.len {
		c := t[i]
		if c == `"` || c == `'` {
			if depth == 0 && !intok {
				n++
				intok = true
			}
			mut q := i + 1
			for q < t.len && t[q] != c {
				q += if t[q] == `\\` { 2 } else { 1 }
			}
			if q >= t.len {
				return none
			}
			i = q + 1
			continue
		}
		if c == `[` || c == `(` || c == `{` {
			if depth == 0 && !intok {
				n++
			}
			depth++
		} else if c == `]` || c == `)` || c == `}` {
			if depth == 0 {
				return n
			}
			depth--
		} else if c == ` ` || c == `\n` || c == `\t` {
			if depth == 0 {
				intok = false
			}
		} else if depth == 0 && !intok {
			n++
			intok = true
		}
		i++
	}
	return none
}

// min_args.v's map literals: name -> floor (lines `'name': n`); no file (a
// tree before the fix) reads as no floors, and the sweep still runs
fn net_sweep_table() map[string]int {
	src := os.read_file(os.join_path(net_sweep_src, 'min_args.v')) or { return map[string]int{} }
	mut m := map[string]int{}
	for line in src.split_into_lines() {
		l := line.trim_space()
		if !l.starts_with("'") || !l.contains("':") {
			continue
		}
		name := l[1..].all_before("'")
		n := l.all_after("':").trim_space().int()
		if net_sweep_is_name(name) && n > 0 {
			m[name] = n
		}
	}
	return m
}

fn net_sweep_call(name string, n int, kind string) string {
	mut s := '[\$' + name
	for _ in 0 .. n {
		s += ' ' + kind
	}
	return s + ']'
}

struct NetSweepRun {
	dir string
	cx  string
mut:
	runs int
	bad  []string
}

fn (mut r NetSweepRun) exec(prog string) string {
	f := os.join_path(r.dir, 'sweep.cx')
	os.write_file(f, prog) or { panic(err) }
	r.runs++
	res := os.execute('cd ${os.quoted_path(r.dir)} && perl -e "alarm 60; exec @ARGV" ${os.quoted_path(r.cx)} --allow-all sweep.cx < /dev/null 2>&1')
	return res.output
}

fn (mut r NetSweepRun) batch(calls []string) {
	mut prog := '[r'
	for c in calls {
		prog += ' [\$is-err ${c}]'
	}
	prog += ']'
	out := r.exec(prog)
	if !out.contains('V panic') && out.contains('[r ') {
		return
	}
	if calls.len == 1 {
		why := if out.contains('V panic') { 'V panic' } else { 'no answer' }
		r.bad << '${calls[0]}: ${why}: ${out.limit(160).replace('\n', ' ')}'
		return
	}
	half := calls.len / 2
	r.batch(calls[..half])
	r.batch(calls[half..])
}

fn net_sweep_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx-net-min-args-${tag}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn test_no_call_of_a_pack_name_ends_the_process() {
	cx := testenv.cx_bin()
	names := net_sweep_names()
	assert names.len > 80, 'read ${names.len} names out of ${net_sweep_src}'
	for n in net_sweep_issue_names {
		assert n in names, '${n} is not among the names read out of ${net_sweep_src}'
	}
	stdmin := net_sweep_stdlib_min()
	table := net_sweep_table()
	mut calls := []string{}
	for name in names {
		calls << net_sweep_call(name, 0, '')
		mut short := map[int]bool{}
		short[1] = true
		if k := stdmin[name] {
			if k >= 2 {
				short[k - 1] = true
			}
		}
		if k := table[name] {
			if k >= 2 {
				short[k - 1] = true
			}
		}
		for n, _ in short {
			for kind in net_sweep_kinds {
				calls << net_sweep_call(name, n, kind)
			}
		}
	}
	dir := net_sweep_dir('sweep')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut r := NetSweepRun{
		dir: dir
		cx:  cx
	}
	for i := 0; i < calls.len; i += 64 {
		r.batch(calls[i..if i + 64 < calls.len { i + 64 } else { calls.len }])
	}
	println('net min_args sweep: ${names.len} names, ${calls.len} calls, ${r.runs} runs, ${r.bad.len} ended the process')
	for b in r.bad {
		println('  ${b}')
	}
	assert r.bad.len == 0, '${r.bad.len} calls ended the process (first: ${r.bad.first()})'
}

fn test_every_issue_name_has_a_floor_and_none_refuses_a_stdlib_call() {
	stdmin := net_sweep_stdlib_min()
	table := net_sweep_table()
	mut missing := []string{}
	for n in net_sweep_issue_names {
		if n !in table {
			missing << n
		}
	}
	assert missing.len == 0, 'no floor declared for ${missing.len} names: ${missing.join(' ')}'
	mut over := []string{}
	for name, k in table {
		if m := stdmin[name] {
			if k > m && m > 0 {
				over << '${name}: floor ${k}, a stdlib call passes ${m}'
			}
		}
	}
	assert over.len == 0, over.join('; ')
}

fn test_a_call_below_a_floor_answers_cxer0100_naming_the_builtin() {
	cx := testenv.cx_bin()
	table := net_sweep_table()
	assert table.len >= net_sweep_issue_names.len, 'read ${table.len} floors'
	dir := net_sweep_dir('msg')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut r := NetSweepRun{
		dir: dir
		cx:  cx
	}
	mut wrong := []string{}
	mut names := table.keys()
	names.sort()
	for name in names {
		k := table[name]
		counts := if k == 1 { [0] } else { [0, k - 1] }
		for n in counts {
			out := r.exec(net_sweep_call(name, n, '"x"'))
			want := '${name}: expected at least ${k} argument(s), got ${n}'
			if !out.contains('cx-err:CXER0100') || !out.contains(want) {
				wrong << '${net_sweep_call(name, n, '"x"')} -> ${out.limit(160).replace('\n',
					' ')}'
			}
		}
	}
	assert wrong.len == 0, '${wrong.len} calls below a floor did not answer CXER0100 "<name>: expected at least <n> argument(s), got <m>" (first: ${wrong.first()})'
}
