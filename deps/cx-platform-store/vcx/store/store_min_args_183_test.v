// store_min_args_183_test.v — https://github.com/cx-home/cx-platform-store/issues/183:
// no call of a name this pack registers ends the process. Every store-, journal-,
// live-, audit-, graph- and ft- name vcx/store holds as a literal (each native's
// match arm names it) is called through the built cx with no arguments, with one
// argument of each kind (a string, an int, an element, a bool, an open store
// handle, an open journal handle), with a handle and one more argument, and with
// one argument fewer than its floor (store_min_args.v) and than the fewest any
// stdlib call passes; a V panic (`array.get: index out of range`) in any of them
// fails the test with the call. A literal that is no builtin answers
// E_NO_CALLABLE, which is an err like any other here.
//
// The calls run in batches, `[r [$is-err CALL] …]` (is-err answers before an err
// propagates, so one err does not stop the batch); a batch that does not answer
// its [r …] is split until the call that ended it stands alone. A handle kind is
// an open call written in place, so every call gets a store or journal of its
// own (a close in one call cannot hide a later call's read).
//
// It also holds the table to two rules: a call below a floor answers CXER0100
// naming the builtin and its count (core's one check, cx-core-code#415, reading
// the floors this pack declares with ring2_min_args_register), and a floor is
// never more than the fewest arguments a stdlib call passes.
import os
import testenv

const msw_repo = os.dir(os.dir(@DIR))
const msw_src = @DIR
const msw_stdlib = os.join_path(os.dir(os.dir(@DIR)), 'stdlib')

const msw_prefixes = ['store-', 'journal-', 'live-', 'audit-', 'graph-', 'ft-']

// a name whose call does not return by its own design, never by a panic: called
// only with fewer arguments than this
const msw_skip = {
	'store-serve-local': 2 // [$store-serve-local s principals] serves until stopped: its job
}

const msw_scalars = ['"x"', '1', '[a b=1]', 'true']
const msw_handles = ['[\$store-open "mem://"]', '[\$journal-open "mem://msw183" "acme"]']

fn msw_is_name(s string) bool {
	if s.len < 3 || !(s[0] >= `a` && s[0] <= `z`) || !s.contains('-')
		|| s.ends_with('-') || s.contains('--') {
		return false
	}
	for c in s {
		if !((c >= `a` && c <= `z`) || (c >= `0` && c <= `9`) || c == `-`) {
			return false
		}
	}
	mut ok := false
	for p in msw_prefixes {
		if s.starts_with(p) && s.len > p.len {
			ok = true
		}
	}
	return ok
}

// every pack-prefixed 'a-b' literal in vcx/store's non-test sources
fn msw_names() []string {
	mut seen := map[string]bool{}
	for f in os.ls(msw_src) or { []string{} } {
		if !f.ends_with('.v') || f.ends_with('_test.v') {
			continue
		}
		src := os.read_file(os.join_path(msw_src, f)) or { continue }
		mut i := 0
		for i < src.len {
			if src[i] != `'` {
				i++
				continue
			}
			mut j := i + 1
			for j < src.len && ((src[j] >= `a` && src[j] <= `z`)
				|| (src[j] >= `0` && src[j] <= `9`) || src[j] == `-`) {
				j++
			}
			if j < src.len && src[j] == `'` && msw_is_name(src[i + 1..j]) {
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

// the top-level items from `from` to the bracket that closes the call
fn msw_count_args(t string, from int) ?int {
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

// the fewest arguments any [$name …] call in stdlib/*.cx passes
fn msw_stdlib_min() map[string]int {
	mut m := map[string]int{}
	for f in os.ls(msw_stdlib) or { []string{} } {
		if !f.ends_with('.cx') {
			continue
		}
		t := os.read_file(os.join_path(msw_stdlib, f)) or { continue }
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
			if !msw_is_name(name) || e >= t.len || !(t[e] == ` ` || t[e] == `\n` || t[e] == `]`) {
				continue
			}
			n := msw_count_args(t, e) or { continue }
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

// store_min_args.v's rows: name -> floor (a tree before the fix has none, and
// the sweep still runs)
fn msw_table() map[string]int {
	src := os.read_file(os.join_path(msw_src, 'store_min_args.v')) or { return map[string]int{} }
	mut m := map[string]int{}
	for line in src.split_into_lines() {
		l := line.trim_space()
		if !l.starts_with("'") || !l.contains("':") {
			continue
		}
		name := l[1..l.index("':") or { continue }]
		n := l.all_after("':").all_before('//').trim_space().int()
		if msw_is_name(name) && n > 0 {
			m[name] = n
		}
	}
	return m
}

fn msw_call(name string, args []string) string {
	mut s := '[\$' + name
	for a in args {
		s += ' ' + a
	}
	return s + ']'
}

fn msw_fill(first string, rest string, n int) []string {
	mut a := []string{}
	if n == 0 {
		return a
	}
	a << first
	for _ in 1 .. n {
		a << rest
	}
	return a
}

struct MswRun {
	dir string
	cx  string
mut:
	runs int
	bad  []string
}

fn (mut r MswRun) exec(prog string) string {
	f := os.join_path(r.dir, 'msw.cx')
	os.write_file(f, prog) or { panic(err) }
	r.runs++
	res :=
		os.execute('cd ${os.quoted_path(r.dir)} && perl -e "alarm 60; exec @ARGV" ${os.quoted_path(r.cx)} --allow-all msw.cx < /dev/null 2>&1')
	return res.output
}

fn (mut r MswRun) batch(calls []string) {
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

fn msw_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx-store-min-args-${tag}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn test_no_call_of_a_pack_name_ends_the_process() {
	cx := testenv.cx_bin()
	names := msw_names()
	assert names.len > 150, 'read ${names.len} names out of ${msw_src}'
	for want in ['store-put-doc', 'journal-head', 'ft-search-store', 'live-close'] {
		assert want in names, '${want} is not among the names read out of ${msw_src}'
	}
	stdmin := msw_stdlib_min()
	table := msw_table()
	mut calls := []string{}
	for name in names {
		below := msw_skip[name] or { 1 << 20 }
		calls << msw_call(name, [])
		mut kinds := msw_scalars.clone()
		kinds << msw_handles
		for k in kinds {
			calls << msw_call(name, [k])
		}
		// a handle and one more: the arms that read past the handle
		mut short := map[int]bool{}
		short[2] = true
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
			for s in msw_scalars {
				calls << msw_call(name, msw_fill(s, s, n))
				for h in msw_handles {
					calls << msw_call(name, msw_fill(h, s, n))
				}
			}
		}
	}
	dir := msw_dir('sweep')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut r := MswRun{
		dir: dir
		cx:  cx
	}
	for i := 0; i < calls.len; i += 64 {
		r.batch(calls[i..if i + 64 < calls.len { i + 64 } else { calls.len }])
	}
	println('store min-args sweep: ${names.len} names, ${calls.len} calls, ${r.runs} runs, ${r.bad.len} ended the process')
	for b in r.bad {
		println('  ${b}')
	}
	assert r.bad.len == 0, '${r.bad.len} calls of this pack\'s names ended the process (first: ${r.bad.first()})'
}

fn test_a_call_below_a_floor_answers_cxer0100_naming_the_builtin() {
	cx := testenv.cx_bin()
	table := msw_table()
	assert table.len >= 28, 'read ${table.len} floors out of ${msw_src}/store_min_args.v'
	dir := msw_dir('msg')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut r := MswRun{
		dir: dir
		cx:  cx
	}
	mut wrong := []string{}
	mut names := table.keys()
	names.sort()
	for name in names {
		k := table[name]
		mut shapes := [][]string{}
		shapes << []string{}
		if k >= 2 {
			for h in msw_handles {
				shapes << msw_fill(h, '"x"', k - 1)
			}
		}
		for args in shapes {
			call := msw_call(name, args)
			out := r.exec(call)
			want := '${name}: expected at least ${k} argument(s), got ${args.len}'
			if !out.contains('cx-err:CXER0100') || !out.contains(want) {
				wrong << '${call} -> ${out.limit(160).replace('\n', ' ')}'
			}
		}
	}
	assert wrong.len == 0, '${wrong.len} calls below a floor did not answer CXER0100 "<name>: expected at least <n> argument(s), got <m>" (first: ${wrong.first()})'
}

fn test_a_floor_never_refuses_a_stdlib_call() {
	stdmin := msw_stdlib_min()
	table := msw_table()
	assert table.len >= 28, 'read ${table.len} floors'
	mut read := 0
	mut over := []string{}
	for name, k in table {
		if m := stdmin[name] {
			read++
			if k > m {
				over << '${name}: floor ${k}, a stdlib call passes ${m}'
			}
		}
	}
	assert read >= 20, 'only ${read} of ${table.len} floored names have a call in ${msw_stdlib}'
	assert over.len == 0, over.join('; ')
}
