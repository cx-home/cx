module main

import os
import testenv

// io_walk_links_test.v — cx-home/cx-core-code#146: $io:walk over a tree with a
// symlink cycle (a/b/up -> ../..) yields a/b/f.sh once and stops at the link
// that closes the cycle; follow-links=false does not descend into a link at all;
// and, when following, every directory is entered at most once per walk (the
// owner's ruling (a), 2026-10-17): the tree c, reached as c and through the
// non-cyclic link a/l -> ../c, is walked once, under whichever path comes first,
// and a/x -> ../c a third time changes nothing. Before the fix: 132 entries,
// a/b/f.sh repeated to the path limit.

fn walk_tree() string {
	root := os.join_path(os.temp_dir(), 'cx_walk146_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(os.join_path(root, 'a', 'b')) or { panic(err) }
	os.mkdir_all(os.join_path(root, 'c')) or { panic(err) }
	os.write_file(os.join_path(root, 'a', 'b', 'f.sh'), 'x') or { panic(err) }
	os.write_file(os.join_path(root, 'c', 'g.txt'), 'y') or { panic(err) }
	os.symlink('../..', os.join_path(root, 'a', 'b', 'up')) or { panic(err) }
	os.symlink('../c', os.join_path(root, 'a', 'l')) or { panic(err) }
	os.symlink('../c', os.join_path(root, 'a', 'x')) or { panic(err) }
	return root
}

fn walk_files(root string, opt string) []string {
	prog := "[?lib 'cx-stdlib/io' as=io] [?for [in \$e [?to-sequence [\$io:walk '${root}'${opt}]]] [where \$e@is-file] [yield \$e@path]]"
	r := os.execute('${os.quoted_path(testenv.cx_bin())} --allow-read -e ${os.quoted_path(prog)}')
	assert r.exit_code == 0, r.output
	return r.output.replace(root + '/', '').split_any("(), '\n").filter(it != '')
}

fn test_walk_stops_at_a_link_cycle_and_enters_each_directory_once() {
	root := walk_tree()
	defer { os.rmdir_all(root) or {} }
	files := walk_files(root, '')
	assert files.filter(it.ends_with('f.sh')).len == 1, 'f.sh repeated through the cycle: ${files}'
	assert 'a/b/f.sh' in files, '${files}'
	// c is entered once: g.txt is yielded under exactly one of c, a/l and a/x
	g := files.filter(it.ends_with('g.txt'))
	assert g.len == 1, 'c walked more than once: ${files}'
	assert g[0] in ['c/g.txt', 'a/l/g.txt', 'a/x/g.txt'], '${files}'
	assert files.len == 2, '${files}'
}

fn test_walk_follow_links_false_does_not_descend_into_links() {
	root := walk_tree()
	defer { os.rmdir_all(root) or {} }
	files := walk_files(root, ' follow-links=false')
	assert files.len == 2, '${files}'
	assert 'a/b/f.sh' in files && 'c/g.txt' in files, '${files}'
}
