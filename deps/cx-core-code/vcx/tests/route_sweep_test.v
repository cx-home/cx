module main

import os
import sync
import testenv

// route_sweep_test.v — https://github.com/cx-home/cx-core-code/issues/413 (the
// judgement of levers 1 and 2, issuecomment-7594041444): the builtin route
// (builtin_route.v) asks a name only of the stages whose declarations cover it,
// and since d2a6fd906 a name whose prefix a ring-2 env-free pack registered
// takes the env-free chain alone. A stage that answered such a name without
// declaring it would now be skipped, and the name would read "no callable".
// testdata/route_sweep_names.txt is every pack-prefixed builtin name the
// platform's sources call (io, http, net, sql, store, session, … : 1,039 names
// at d2a6fd906). Each is called with no arguments with the route
// (default) and without it (CX_BUILTIN_ROUTE=0, every stage asked): the two
// answers must be of one kind: the same first word, the same err code (a
// no-argument call that panics, cx-core-code#415, reads `V panic:`).

fn sweep_norm(s string) string {
	line := s.trim_space().split_into_lines()[0] or { '' }
	// the answer's kind, not its value (a key pair, a clock, a port differ
	// between two runs): the first word, and an err's code
	head := line.all_before(' ')
	code := if line.contains('code=') { line.all_after('code=').all_before(' ') } else { '' }
	return '${head} ${code}'
}

fn sweep_call(cx string, name string, envs string) string {
	r := os.execute('${envs} ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path('[$' + name + ']')} < /dev/null 2>&1')
	return sweep_norm(r.output)
}

struct SweepOut {
mut:
	mu  &sync.Mutex = sync.new_mutex()
	bad []string
}

fn sweep_part(cx string, names []string, mut o SweepOut) {
	for n in names {
		a := sweep_call(cx, n, '')
		b := sweep_call(cx, n, 'CX_BUILTIN_ROUTE=0')
		if a != b {
			o.mu.lock()
			o.bad << '${n}: routed `${a#[..160]}` vs every stage `${b#[..160]}`'
			o.mu.unlock()
		}
	}
}

fn test_every_pack_name_answers_as_the_whole_chain_does() {
	cx := testenv.cx_bin()
	src := os.join_path(os.dir(@FILE), 'testdata', 'route_sweep_names.txt')
	names := (os.read_file(src) or { panic(err) }).split_into_lines().filter(it.trim_space() != '')
	assert names.len >= 1000, 'the name list: ${names.len}'
	mut o := &SweepOut{}
	nw := 6
	mut ths := []thread{}
	mut parts := [][]string{len: nw}
	for i, n in names {
		parts[i % nw] << n
	}
	for w in 0 .. nw {
		ths << spawn sweep_part(cx, parts[w], mut o)
	}
	ths.wait()
	assert o.bad.len == 0, '${o.bad.len} names answer otherwise with the route:\n' + o.bad.join('\n')
}
