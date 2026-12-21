@[has_globals]
module cx

import sync

// source_files.v — the id table behind Position.file (cx-private#1812
// section 4, GAPS-1).
//
// A refusal raised inside a `[?lib]`-loaded module FILE named the CALLER's
// position (1545-a's call-site rule, written for the bundled stdlib a writer
// cannot open), so a refusal deep in a solution's module pointed at the
// corpus case's call and cost a debugging round. A module the writer loaded
// from a file IS a text the writer can open; its def bodies are parsed at
// their place in that file, and each position carries the file as a small
// integer id — an int, not a string, so the AST and the evaluator's position
// slot stay as cheap as they were. Id 0 is the program's own text.

__global (
	g_source_files_mu &sync.Mutex
	g_source_files    []string
)

// source_file_id interns `name` (a module resolver as the program wrote it,
// `./rt.cx`) and answers its id, ≥ 1. The same name always answers the same
// id for the life of the process.
pub fn source_file_id(name string) int {
	g_source_files_mu.lock()
	defer {
		g_source_files_mu.unlock()
	}
	for i, n in g_source_files {
		if n == name {
			return i + 1
		}
	}
	g_source_files << name
	return g_source_files.len
}

// source_file_name answers the name behind an id, '' for 0 or an unknown id.
pub fn source_file_name(id int) string {
	if id <= 0 {
		return ''
	}
	g_source_files_mu.lock()
	defer {
		g_source_files_mu.unlock()
	}
	if id > g_source_files.len {
		return ''
	}
	return g_source_files[id - 1]
}
