// builtin_min_args_sweep_test.v — https://github.com/cx-home/cx-core-code/issues/415:
// no builtin call ends the process. Every hyphenated name vcx/code holds as a
// literal (each builtin's match arm names it) is called through the built cx
// with no arguments, with one argument of each kind, and with one argument
// fewer than the fewest any stdlib call passes (and than its builtin_min_args
// floor); a V panic (`array.get: index out of range`) in any of them fails the
// test with the call. A name that is no builtin answers E_NO_CALLABLE, which is
// an err like any other here.
//
// The calls run in batches, `[r [$is-err CALL] …]` (is-err answers before an
// err propagates, so one err does not stop the batch); a batch that does not
// answer its [r …] is split until the call that ended it stands alone.
//
// It also holds the table (vcx/code/builtin_min_args.v) to two rules: a floor
// is never more than the fewest arguments a stdlib call passes (the stdlib's own
// call must never be refused), and a call below a floor answers CXER0100 naming
// the builtin and its count.
import os
import testenv

const sweep_root = os.dir(@VMODROOT)
const sweep_code = os.join_path(@VMODROOT, 'code')
const sweep_stdlib = os.join_path(os.dir(@VMODROOT), 'stdlib')

// a name whose call ends the process by its own design, never by a panic:
// called only with fewer arguments than this (-1: not called)
const sweep_skip = {
	'env-abort': -1 // aborts the process: its job
	'env-exit':  1 // [$env-exit <code>] exits: its job
}

// the argument kinds a call is made with: a string, an int, an element, a bool
const sweep_kinds = ['"x"', '1', '[a b=1]', 'true']

fn sweep_is_name(s string) bool {
	if s.len < 3 || !(s[0] >= `a` && s[0] <= `z`) || !s.contains('-')
		|| s.ends_with('-') || s.contains('--') {
		return false
	}
	for c in s {
		if !((c >= `a` && c <= `z`) || (c >= `0` && c <= `9`) || c == `-`) {
			return false
		}
	}
	return true
}

// every 'a-b' literal in vcx/code's non-test sources
fn sweep_names() []string {
	mut seen := map[string]bool{}
	for f in os.ls(sweep_code) or { []string{} } {
		if !f.ends_with('.v') || f.ends_with('_test.v') {
			continue
		}
		src := os.read_file(os.join_path(sweep_code, f)) or { continue }
		mut i := 0
		for i < src.len {
			if src[i] != `'` {
				i++
				continue
			}
			// a quote, name characters, a quote — an apostrophe in a comment
			// starts no pair, so it cannot shift the pairs after it
			mut j := i + 1
			for j < src.len && ((src[j] >= `a` && src[j] <= `z`)
				|| (src[j] >= `0` && src[j] <= `9`) || src[j] == `-`) {
				j++
			}
			if j < src.len && src[j] == `'` && sweep_is_name(src[i + 1..j]) {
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

// the fewest arguments any [$name …] call in stdlib/*.cx passes: top-level
// items between the name and the call's closing bracket
fn sweep_stdlib_min() map[string]int {
	mut m := map[string]int{}
	for f in os.ls(sweep_stdlib) or { []string{} } {
		if !f.ends_with('.cx') {
			continue
		}
		t := os.read_file(os.join_path(sweep_stdlib, f)) or { continue }
		mut at := 0
		for {
			k := t.index_after('[\$', at) or { break }
			mut e := k + 2
			for e < t.len && ((t[e] >= `a` && t[e] <= `z`)
				|| (t[e] >= `0` && t[e] <= `9`) || t[e] == `-`) {
				e++
			}
			name := t[k + 2..e]
			at = e
			if !sweep_is_name(name) || e >= t.len || !(t[e] == ` ` || t[e] == `\n` || t[e] == `]`) {
				continue
			}
			n := sweep_count_args(t, e) or { continue }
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
fn sweep_count_args(t string, from int) ?int {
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
			// the string's close: the next unescaped quote of its kind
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

// builtin_min_args.v's arms: name -> floor
fn sweep_table() map[string]int {
	// no table yet (a tree before the fix) reads as no floors: the sweep still runs
	src := os.read_file(os.join_path(sweep_code, 'builtin_min_args.v')) or {
		return map[string]int{}
	}
	body := src.all_after('fn builtin_min_args(name string) int {').all_before('else {')
	mut m := map[string]int{}
	mut names := []string{}
	for line in body.split_into_lines() {
		l := line.trim_space()
		if l.starts_with('return ') {
			n := l.all_after('return ').int()
			for x in names {
				m[x] = n
			}
			names.clear()
			continue
		}
		for part in l.split(',') {
			p := part.trim_space().trim_right(' {')
			if p.len > 2 && p.starts_with("'") && p.ends_with("'") {
				names << p[1..p.len - 1]
			}
		}
	}
	return m
}

fn sweep_call(name string, n int, kind string) string {
	mut s := '[\$' + name
	for _ in 0 .. n {
		s += ' ' + kind
	}
	return s + ']'
}

struct SweepRun {
	dir string
	cx  string
mut:
	runs int
	bad  []string
}

fn (mut r SweepRun) exec(prog string) string {
	f := os.join_path(r.dir, 'sweep.cx')
	os.write_file(f, prog) or { panic(err) }
	r.runs++
	res :=
		os.execute('cd ${os.quoted_path(r.dir)} && perl -e "alarm 60; exec @ARGV" ${os.quoted_path(r.cx)} --allow-all sweep.cx < /dev/null 2>&1')
	return res.output
}

fn (mut r SweepRun) batch(calls []string) {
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

fn test_no_builtin_call_ends_the_process() {
	cx := testenv.cx_bin()
	names := sweep_names()
	assert names.len > 1000, 'read ${names.len} names out of ${sweep_code}'
	stdmin := sweep_stdlib_min()
	table := sweep_table()
	mut calls := []string{}
	for name in names {
		below := sweep_skip[name] or { 1 << 20 }
		if below > 0 {
			calls << sweep_call(name, 0, '')
		}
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
			if n >= below {
				continue
			}
			for kind in sweep_kinds {
				calls << sweep_call(name, n, kind)
			}
		}
	}
	dir := os.join_path(os.temp_dir(), 'cx-min-args-sweep-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut r := SweepRun{
		dir: dir
		cx:  cx
	}
	for i := 0; i < calls.len; i += 64 {
		r.batch(calls[i..if i + 64 < calls.len { i + 64 } else { calls.len }])
	}
	println('builtin_min_args sweep: ${names.len} names, ${calls.len} calls, ${r.runs} runs, ${r.bad.len} ended the process')
	for b in r.bad {
		println('  ${b}')
	}
	assert r.bad.len == 0, '${r.bad.len} builtin calls ended the process (first: ${r.bad.first()})'
}

fn test_a_floor_never_refuses_a_stdlib_call() {
	stdmin := sweep_stdlib_min()
	table := sweep_table()
	assert table.len > 500, 'read ${table.len} floors'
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
	table := sweep_table()
	dir := os.join_path(os.temp_dir(), 'cx-min-args-msg-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut r := SweepRun{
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
			out := r.exec(sweep_call(name, n, '"x"'))
			want := '${name}: expected at least ${k} argument(s), got ${n}'
			if !out.contains('cx-err:CXER0100') || !out.contains(want) {
				wrong << '${sweep_call(name, n, '"x"')} -> ${out.limit(160).replace('\n', ' ')}'
			}
		}
	}
	assert wrong.len == 0, '${wrong.len} calls below a floor did not answer CXER0100 "<name>: expected at least <n> argument(s), got <m>" (first: ${wrong.first()})'
}
