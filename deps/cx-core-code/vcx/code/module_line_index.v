module code

import cx
import sync

// module_line_index.v — https://github.com/cx-home/cx-core-code/issues/391: a
// lazily built def's body is parsed at its first call
// (module_def_body_parse_from), at the line and column of its place in the
// module file. That position was counted over the file from byte 0 to the def
// at every forced def, so a run that calls many defs of a big path-form library
// (https://github.com/cx-home/cx-core-code/issues/378) was quadratic in the
// file: 3,000 defs of a 1.18 MB library, every def called, 74 G instructions
// against 4.3 G eager. The newline offsets of a module's source are now read
// once, and a position is a binary search over them.

// ModLineIdx is one source's newline offsets. It holds the source itself, so
// the bytes its key names stay alive while the entry is kept (no other source
// can take that address).
struct ModLineIdx {
	src string
	nl  []int
}

// ModLineCache: every source's index, by the address of its bytes (a const
// pointer, mutated under mod_line_idx_mu: this module takes no __global)
struct ModLineCache {
mut:
	m map[u64]&ModLineIdx
}

const mod_line_cache = &ModLineCache{}

const mod_line_idx_mu = sync.new_mutex()

// mod_line_idx answers SRC's newline offsets, read on the first ask
fn mod_line_idx(src string) &ModLineIdx {
	key := u64(voidptr(src.str))
	mod_line_idx_mu.lock()
	defer {
		mod_line_idx_mu.unlock()
	}
	mut c := unsafe { &ModLineCache(mod_line_cache) }
	if e := c.m[key] {
		if e.src.len == src.len {
			return e
		}
	}
	mut nl := []int{cap: src.len / 48 + 1}
	for i in 0 .. src.len {
		if unsafe { src.str[i] } == `\n` {
			nl << i
		}
	}
	e := &ModLineIdx{
		src: src
		nl:  nl
	}
	c.m[key] = e
	return e
}

// mod_source_position answers the position of byte AT of SRC read from line 1
// column 1 of FILE: cx.position_advanced_by(that start, src[..at]), without
// reading the bytes before AT again (columns count bytes, as there)
fn mod_source_position(src string, at int, file int) cx.Position {
	idx := mod_line_idx(src)
	// k: the newlines before AT
	mut lo := 0
	mut hi := idx.nl.len
	for lo < hi {
		mid := (lo + hi) / 2
		if idx.nl[mid] < at {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	k := lo
	col := if k == 0 { at + 1 } else { at - idx.nl[k - 1] }
	return cx.Position{
		offset: at
		line:   1 + k
		col:    col
		file:   file
	}
}
