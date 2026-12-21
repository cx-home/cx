module code

// Grant-suffix discipline for the CLI capability flags (#1059, RULED: 1061-a).
//
// `--allow-<cap>=RESOURCE` is the scope spelling. THREE capabilities enforce
// it: `net`, whose host[:port] scope narrows the dialable set, and — since
// RULED: 1061-a — `read` and `write`, whose PATH ROOTS narrow the reachable
// filesystem. Each is checked at the effect point, never at the flag.
//
// `read` and `write` carried the spelling and DROPPED it on the floor until
// #1059 — `cx --allow-read=/tmp p.cx` parsed to the bare `read` grant and the
// program could read `/etc/hosts`, silently, exit 0. The suffix looked like a
// boundary and was not one. That is the #713 / #880 fail-open-silence class,
// in the one direction a deny-by-default capability system must never be
// silent in: OVER-grant. #1059 made the suffix REFUSE; 1061-a makes it MEAN
// what it says, which is the real fix, and moves the refusal to every
// capability whose scoping is still unenforced (`env`, `clock`, `random`,
// `subprocess`, `eval`, `secret-reveal`) — so no grant surface anywhere
// accepts-and-ignores a resource again.
//
// The bare grants are untouched: `--allow-read` / `--allow-write` with no
// `=` still grant exactly what they always granted, the whole filesystem.
// A scope NARROWS; it never widens, and it is never implicit.

// scope_enforced_caps names the capabilities whose `=RESOURCE` suffix the
// engine ENFORCES at the effect point: `net` (host[:port] globs, since #47)
// and — since RULED: 1061-a — `read` and `write` (path roots, one
// canonicalizer and one admission function, `code.caps_path_allowed`).
pub fn scope_enforced_caps() []string {
	return ['net', 'read', 'write']
}

// scope_unenforced_caps is now `capability_names()` MINUS the enforced three
// — `env`, `clock`, `random`, `subprocess`, `eval`, `secret-reveal`. Each
// REFUSES a suffix rather than accepting it as a no-op.
//
// It used to be the literal list `['read', 'write', 'env']`: the three whose
// suffix reads as a real boundary and was PROBED fail-open at v0.16.0 (version-literal-ok).
// The other non-net capabilities kept accepting and
// ignoring one — `--allow-env=HOME` appears in documentation as the normal
// invocation and granted BLANKET env authority, and `subprocess` has an
// allowed-executables constraint in security.md §2 that no guard enforces.
// #1061 §6 recorded that fail-open for a decision; 1061-a (6) takes it: the
// accept-and-ignore ends, the refusal covers every capability whose scoping
// is not enforced, and closing one is removing its name from this derivation
// by ENFORCING it, never by loosening the refusal.
pub fn scope_unenforced_caps() []string {
	return capability_names().filter(it !in scope_enforced_caps())
}

// grant_scope_refusal returns the usage diagnostic for an unenforceable
// `--allow-<cap>=RESOURCE`, or an empty slice when the argument is fine.
//
// `cmd` is the command word for the diagnostic prefix ('cx',
// 'cx eval', 'cx diagram', …), `arg` the flag as typed, `cap_name` the
// capability parsed out of it, and `rest` everything after `--allow-`
// (i.e. `cap` or `cap=resource`).
pub fn grant_scope_refusal(cmd string, arg string, cap_name string, rest string) []string {
	if !rest.contains('=') {
		return []string{}
	}
	suffix := rest.all_after('=')
	// An EMPTY suffix on an enforced scope names no resource at all. It is a
	// usage error rather than the bare grant: `--allow-read=` reads as a
	// narrowing that narrows to nothing, and guessing which of the two the
	// caller meant is exactly the silence this whole flag family exists to
	// end (RULED: 1061-a).
	if suffix == '' && cap_name in scope_enforced_caps() {
		return [
			'${cmd}: ${arg}: the scope is EMPTY — `--allow-${cap_name}=` names no resource',
			'  to scope it, name one:        --allow-${cap_name}=${grant_scope_example(cap_name)}',
			'  to grant it unscoped, drop the `=`:  --allow-${cap_name}',
		]
	}
	if cap_name !in scope_unenforced_caps() {
		return []string{}
	}
	shown := if suffix == '' { '(empty)' } else { suffix }
	// env scopes a variable name; subprocess an executable.
	kind := if cap_name == 'env' { 'per-name' } else { 'per-resource' }
	breadth := if cap_name == 'env' { 'every variable' } else { 'every resource it reaches' }
	return [
		'${cmd}: ${arg}: ${cap_name} scoping is NOT IMPLEMENTED — the resource `${shown}` would be IGNORED and the grant would be BLANKET ${cap_name} authority over ${breadth}, not the narrowing this spells (cx-home/cx-private#1059)',
		'  the accepted spelling is the bare grant:  --allow-${cap_name}',
		'  it grants ${cap_name} over ${breadth} — which is what the suffixed form has always done — so say it explicitly instead of appearing to narrow it',
		'  real ${kind} ${cap_name} scoping is tracked at cx-home/cx-private#1061',
		'  `--allow-read=PATH`, `--allow-write=PATH` and `--allow-net=host[:port]` are the grants whose scope IS enforced today',
	]
}

// grant_scope_example is the placeholder the empty-scope refusal shows.
pub fn grant_scope_example(cap_name string) string {
	return if cap_name == 'net' { 'api.example.com:443' } else { './data' }
}

// grant_scope_root returns the PATH root a `--allow-read=PATH` /
// `--allow-write=PATH` flag names for `want`, or '' when this flag is not
// that capability's scoped form (RULED: 1061-a). Repeatable: several flags
// UNION at the install, and a BARE grant names no root and stays unscoped,
// exactly as a bare `--allow-net` does. The root is canonicalized against the
// process working directory when it is INSTALLED, not here.
pub fn grant_scope_root(cap_name string, rest string, want string) string {
	if cap_name != want || !rest.contains('=') {
		return ''
	}
	return rest.all_after('=').trim_space()
}

// opt_root lifts a possibly-empty root into an option, so a call site reads
// as one line: `if r := opt_root(grant_scope_root(…)) { roots << r }`.
pub fn opt_root(root string) ?string {
	if root == '' {
		return none
	}
	return root
}

// grant_scope_install installs the collected roots on the active set. Called
// at every CLI grant site right after the capability list, beside
// `caps_set_net_hosts` — one place per surface, so a surface cannot record a
// root and forget to enforce it.
pub fn grant_scope_install(read_roots []string, write_roots []string) {
	if read_roots.len > 0 {
		caps_set_read_roots(read_roots)
	}
	if write_roots.len > 0 {
		caps_set_write_roots(write_roots)
	}
}

// refuse_unenforced_grant_scope prints the refusal and exits 2 (the usage
// band) when `arg` carries an unenforceable scope suffix. No-op otherwise.
// Called from every CLI grant parse site, BEFORE any program is read or
// evaluated, so the refusal can never race an effect.
pub fn refuse_unenforced_grant_scope(cmd string, arg string, cap_name string, rest string) {
	lines := grant_scope_refusal(cmd, arg, cap_name, rest)
	if lines.len == 0 {
		return
	}
	for line in lines {
		eprintln(line)
	}
	exit(2)
}
