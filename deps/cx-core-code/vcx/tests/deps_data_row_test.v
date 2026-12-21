module main

import os

// deps_data_row_test.v — cx-core-code#281: this repository's own deps.cxd row
// for cx-core-data must carry every function the code here calls from it.
// Core 6ede33c0 pinned data fee8ce82d while vcx/corpus/grade.v called
// grading.unfaithful_from_env (first in data 1c3e5005): the cx-private tree
// built, because its pin's data row was newer, but a core checkout on its own
// rows (`make deps`, or `make -C deps/cx-core-code deps` inside cx-private) did
// not build its corpus. The other tree's newer row hid the stale one.
//
// The check reads the data AT THIS REPOSITORY'S ROW (git, not the checkout on
// disk, which in the cx-private tree is the pin's row): for every
// `<module>.<function>(` call in vcx/**/*.v whose file imports a top-level
// module of cx-core-data's vcx/, the function is defined in that module at
// the row. No data clone holding the row is a FAILURE, never a skip.

const core_root = os.dir(os.dir(os.dir(@FILE)))

// the cx-core-data row of this repository's deps.cxd
fn data_row() string {
	text := os.read_file(os.join_path(core_root, 'deps.cxd')) or {
		panic('cannot read ${core_root}/deps.cxd: ${err}')
	}
	for line in text.split_into_lines() {
		if line.contains('[dep ') && line.contains('repo=cx-core-data ') {
			for word in line.split(' ') {
				if word.starts_with('sha=') {
					return word.all_after('sha=')
				}
			}
		}
	}
	panic('deps.cxd has no cx-core-data row')
}

fn git(repo string, args string) os.Result {
	return os.execute('git -C ${os.quoted_path(repo)} ${args}')
}

// a cx-core-data clone that holds `row`: CX_CORE_DATA_REPO, then the core's own
// deps/ (a core checkout), then the sibling deps/cx-core-data (the cx-private
// tree). A clone without the commit is fetched at it once.
fn data_repo(row string) string {
	mut cands := []string{}
	env := os.getenv('CX_CORE_DATA_REPO')
	if env != '' {
		cands << env
	}
	cands << os.join_path(core_root, 'deps', 'cx-core-data')
	cands << os.join_path(os.dir(core_root), 'cx-core-data')
	for c in cands {
		if !os.exists(os.join_path(c, '.git')) {
			continue
		}
		if git(c, 'cat-file -e ${row}^{commit}').exit_code == 0 {
			return c
		}
		git(c, 'fetch -q --depth=1 origin ${row}')
		if git(c, 'cat-file -e ${row}^{commit}').exit_code == 0 {
			return c
		}
	}
	panic('no cx-core-data clone holds the deps.cxd row ${row} (looked in ${cands}); set CX_CORE_DATA_REPO')
}

fn is_ident_char(c u8) bool {
	return c.is_letter() || c.is_digit() || c == `_`
}

// the module-level function names defined in vcx/<mod>/ at `row`
fn defined_fns(repo string, row string, mod string) map[string]bool {
	r := git(repo, "grep -h -E '^(pub )?fn [a-z_][a-z0-9_]*[[(]' ${row} -- vcx/${mod}/")
	mut out := map[string]bool{}
	for line in r.output.split_into_lines() {
		name := line.all_after('fn ').trim_space()
		mut end := 0
		for end < name.len && is_ident_char(name[end]) {
			end++
		}
		out[name[..end]] = true
	}
	return out
}

// every `mod.fn(` / `mod.fn[T](` call in `text`, comment lines dropped
fn calls_of(text string, mod string) []string {
	mut out := []string{}
	pre := mod + '.'
	for raw in text.split_into_lines() {
		line := raw.trim_space()
		if line.starts_with('//') {
			continue
		}
		mut i := 0
		for {
			j := line.index_after(pre, i) or { break }
			i = j + pre.len
			if j > 0 && (is_ident_char(line[j - 1]) || line[j - 1] == `.`) {
				continue
			}
			mut e := i
			for e < line.len && is_ident_char(line[e]) {
				e++
			}
			if e == i || !line[i].is_letter() || line[i].is_capital() {
				continue
			}
			mut k := e
			if k < line.len && line[k] == `[` {
				close := line.index_after(']', k) or { continue }
				k = close + 1
			}
			if k < line.len && line[k] == `(` {
				out << line[i..e]
			}
		}
	}
	return out
}

fn test_core_data_row_carries_every_data_function_the_core_calls() {
	row := data_row()
	repo := data_repo(row)
	lt := git(repo, 'ls-tree -d --name-only ${row}:vcx')
	assert lt.exit_code == 0, 'ls-tree ${row}:vcx: ${lt.output}'
	data_mods := lt.output.split_into_lines().filter(it != '')
	assert 'grading' in data_mods, 'cx-core-data ${row} has no vcx/grading: ${data_mods}'
	mut defs := map[string]map[string]bool{}
	mut missing := []string{}
	mut seen := 0
	files := os.walk_ext(os.join_path(core_root, 'vcx'), '.v')
	for f in files {
		rel := f.all_after(core_root + '/')
		if rel.contains('/target/') || rel.contains('/deps/') {
			continue
		}
		text := os.read_file(f) or { continue }
		for mod in data_mods {
			if !text.contains('\nimport ${mod}\n') && !text.starts_with('import ${mod}\n') {
				continue
			}
			if mod !in defs {
				defs[mod] = defined_fns(repo, row, mod)
			}
			for name in calls_of(text, mod) {
				seen++
				if name !in defs[mod] {
					missing << '${rel}: ${mod}.${name}'
				}
			}
		}
	}
	assert seen > 0, 'no call into cx-core-data found under ${core_root}/vcx — the scan is hollow'
	assert missing.len == 0, 'deps.cxd pins cx-core-data ${row}, which lacks ${missing.len} function(s) the core calls:\n${missing.join('\n')}'
}
