module cx

// def_param_list_cap_test.v — a [?def]'s parameter list is sized once at its
// parse (cx-private#1934, start-up memory): the list holds exactly its
// parameters, never a doubled capacity. A DefParam is 384 bytes; a list pushed
// one parameter at a time reallocated 384 + 768 + 1,536 bytes for three
// parameters — 2.4 KB of a stdlib def head's 2.7 KB start-up allocation, and
// a built program loads some three hundred such heads before its first step.
// Red before: three parameters got a capacity of four, five of eight.
fn test_a_defs_parameter_list_is_sized_to_its_parameters() {
	for src in ['[?def a scope=public (\$x) 1]', '[?def b scope=public (\$x \$y \$z) [+ \$x \$y]]',
		'[?def c (\$x \$y \$z \$w \$v) 1]', '[?def d (\$x *\$rest) 1]',
		'[?def e (\$x::int \$y::int=2) 1]', '[?def f (\$a \$b \$c \$d \$e \$f \$g) 1]'] {
		h := parse_def_head(src) or { panic(err) }
		assert h.params.cap == h.params.len, '${src}: a head parse holds ${h.params.len} parameters in a list of capacity ${h.params.cap}'
		n := parse_def(src) or { panic(err) }
		assert n.params.cap == n.params.len, '${src}: a full parse holds ${n.params.len} parameters in a list of capacity ${n.params.cap}'
		assert n.params.len == h.params.len
	}
}

fn test_a_def_without_parameters_parses_as_before() {
	n := parse_def('[?def g () 1]') or { panic(err) }
	assert n.params.len == 0
	m := parse_def('[?def h ((\$a, \$b)) [+ \$a \$b]]') or { panic(err) }
	assert m.params.len == 1
	assert m.params[0].pattern != none
}
