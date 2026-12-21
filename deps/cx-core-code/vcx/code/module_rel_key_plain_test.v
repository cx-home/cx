module code

import os

// module_rel_key_plain_test.v — cx-private#2052: a module key that is already
// a plain path (no '.' or '..' step, no doubled or trailing '/') is answered
// without normalizing it again.
// module_rel_key normalized FULL and ROOT and split both into component arrays
// on every call, and module_bundled_source normalized an absolute key before
// its first lookup: a built fasta (a program file importing './fasta.cx' and
// three bundled modules) allocated 18 KB at its start in os.norm_path,
// os.clean_path and the component arrays (allocation histogram, box-2 arm64)
// for keys that were already normal — more than a 16 KB page, and no
// collection runs before a small program's first output (fasta 25M peak 1.05
// of Go on box-p, bar 1.05). The answers are unchanged.

const rel_root = '/Users/me/prog'

fn rel_key_slow(full string, root string) string {
	// the reading module_rel_key gave before cx-private#2052, kept as the oracle
	f := os.norm_path(full).split('/').filter(it != '')
	r := os.norm_path(root).split('/').filter(it != '')
	if f.len == 0 || r.len == 0 || f[0] != r[0] {
		return os.norm_path(full)
	}
	mut i := 0
	for i < f.len && i < r.len && f[i] == r[i] {
		i++
	}
	mut parts := []string{}
	for _ in i .. r.len {
		parts << '..'
	}
	parts << f[i..]
	return parts.join('/')
}

fn test_a_plain_relative_key_is_answered_as_itself() {
	for k in ['bundled:cx-stdlib/strings', 'cx-stdlib/io', 'fasta.cx', 'lib/m.cx'] {
		got := module_rel_key(k, rel_root)
		assert got == rel_key_slow(k, rel_root), '${k}: ${got}'
		assert voidptr(got.str) == voidptr(k.str), '${k}: a plain relative key is copied by os.norm_path and split into components on every lookup'
	}
}

fn test_a_plain_absolute_key_under_its_root_is_its_tail() {
	for k in ['/Users/me/prog/fasta.cx', '/Users/me/prog/lib/m.cx', '/Users/me/prog'] {
		assert module_rel_key(k, rel_root) == rel_key_slow(k, rel_root), k
	}
}

fn test_every_other_key_reads_as_before() {
	cases := ['/Users/me/other/m.cx', '/Users/me/prog/./m.cx', '/Users/me/prog/../x/m.cx',
		'/Users//me/prog/m.cx', '/Users/me/prog/m.cx/', '/Users/me/progx/m.cx', './m.cx',
		'../m.cx', 'a/../b', 'a/./b', 'Users/me/prog/m.cx', '/', '/Volumes/x/m.cx', 'a//b', 'Users', 'Users/x', '/Users/me/prog/m.cx']
	for root in [rel_root, '/Users/me/prog/', '/Users/me/./prog', '/'] {
		for k in cases {
			assert module_rel_key(k, root) == rel_key_slow(k, root), '${k} under ${root}'
		}
	}
}
