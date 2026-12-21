@[has_globals]
module code

import cx
import hash
import os
import sync

// module_body_image.v — a bundled module's def bodies kept parsed beside its
// cached image (cx-core-code#439). A heads-only module filled from its cached
// image (Module.const_order_file) still parses each def's body from its text
// at the def's first call: the connector's open and first call force ~180
// bodies, ~5 ms of foreign parse (~90 M instructions of the first call). The
// first force of a body writes its program image (cx-core-data's program
// image, as a built executable carries a moved body: program_payload.v)
// beside the module's image, in <image>.bodies, once the image reads back as
// it was written (payload_image_whole); a later run of the same executable
// decodes it there and parses nothing — nor reads the def's text: the record
// carries the def's head (its text up to the body), so the forced def's
// DefNode comes from the record too (module_def_kept, cx-core-code#456: the
// connector's 221 forced defs made 0.6 MB of the binary's embedded texts
// resident). The stale check is the file's name, once a module: it is the
// module image's, named by the digest of the whole module text in the
// executable's own directory, so a changed module text or executable reads
// none. A command's record keeps its two addresses too (src_addr, the trust key
// of its metadata, and code_addr: command_addrs), made from its text at the
// force that wrote it, so a kept command reads no text either; the record file
// is named by the whole module text's digest, so the key stays bound to the
// bytes it addresses. A body that does not parse is not kept (its refusal
// is raised where it is forced, as before). CX_BODY_IMAGE=0 keeps none (the
// A/B arm).
//
// The file: records appended one write each — the def's name, its kept image
// (cx.emit_def_kept_bin: the DefNode its head text parses to and the body's
// program, one string table, each string closed by a 0 byte), the command's
// src_addr and code_addr ('' for a def that is no command), each
// u32-length-prefixed (LE), then a wyhash of the four (u64 LE, body_image_seed:
// a file of the five-part records an older build wrote fails it, is removed and
// written anew). A file with a record that is cut, or one a force reads that
// fails its hash, is removed by its reader, and the run writes it anew.
//
// A force reads the file and nothing else (https://github.com/cx-home/cx-platform-connector/issues/61
// slice S2): the file is MAPPED read-only at the module's first force, once a
// process, and kept mapped for the process; its records are found through an
// index of their names' hashes and offsets (8 bytes a record), made without
// reading the mapping; a force checks and decodes its one record from the mapping, and the decoded head's and body's strings are
// views into it (cx.def_kept_from_bin). Nothing of the file is copied into
// the heap: it was read whole, kept for the process, and every record copied a
// second time (the connector's file twice over, for one force). The head is the
// record's, so a force parses no text (g_force_text_parses).
const body_image_off = os.getenv('CX_BODY_IMAGE') == '0'

const body_image_parts = 4
const body_image_seed = module_image_cache_seed ^ u64(0x5f3c0b0d1e5a0011)

// the records of one module's file, mapped once a process
@[heap]
struct BodyImage {
mut:
	path string
	// img: the file mapped read-only, never unmapped (a decoded body views it)
	img []u8
	// idx: one word a record (body_image_index), sorted
	idx []u64
	// added: the kept images this process appended, by def name (not in img)
	added map[string]BodyRec
}

// BodyRec is one record: the kept image and a command's two addresses, views
// into the mapping (or a record this process appended)
struct BodyRec {
	img       []u8
	src_addr  string
	code_addr string
}

const body_image_mu = sync.new_mutex()

// g_body_images: each module's kept bodies, by file path, mapped at its first
// force in this process
__global g_body_images = map[string]&BodyImage{}

// module_body_image_path answers where MOD's def bodies are kept ('' = not
// kept: no cached image, a writer's file, or switched off).
fn module_body_image_path(mod &Module) string {
	if body_image_off || mod.const_order_file == '' || module_is_writer_file(mod.name) {
		return ''
	}
	return mod.const_order_file.all_before_last('.order') + '.bodies'
}

// body_image_map maps the file at PATH read-only for the process
// (module_image_cache_map; read where no mapping exists); none for a missing
// or empty file
fn body_image_map(path string) ?[]u8 {
	m := module_image_cache_map(path)
	if m.len == 0 {
		return none
	}
	return unsafe { m.str.vbytes(m.len) }
}

// body_rec_part reads the u32 LE length at AT of IMG and answers the part's
// start and end (-1 when it runs past the end)
@[inline]
fn body_rec_part(img []u8, at int) (int, int) {
	if at + 4 > img.len {
		return -1, -1
	}
	n := int(u32(img[at]) | (u32(img[at + 1]) << 8) | (u32(img[at + 2]) << 16) | (u32(img[at + 3]) << 24))
	if n < 0 || at + 4 + n > img.len {
		return -1, -1
	}
	return at + 4, at + 4 + n
}

// body_rec_name is the def name of the record at AT, a view into IMG
@[inline]
fn body_rec_name(img []u8, at int) string {
	a, b := body_rec_part(img, at)
	if a < 0 {
		return ''
	}
	return unsafe { tos(&u8(img.data) + a, b - a) }
}

// body_image_window is the window body_image_index reads the file through
const body_image_window = 16384

// body_image_index answers the index of the file at PATH — one word a record,
// its def name's hash (mi_name_hash) in the high half, its offset in the low
// half, sorted — and whether the records end where the file does. The lengths
// and names are read through one window on the stack, not from the mapping: the
// walk reads every record, and a page of the mapping once read stays resident
// (a full file was 1.0 MB of a run's peak that forced a fifth of its defs).
@[direct_array_access]
fn body_image_index(path string) ([]u64, bool) {
	mut idx := []u64{}
	size := int(os.file_size(path))
	mut f := os.open(path) or { return idx, true }
	defer {
		f.close()
	}
	mut store := [body_image_window]u8{}
	mut win := unsafe { (&u8(&store[0])).vbytes(body_image_window) }
	mut base := 0 // the file offset of win[0]
	mut have := 0
	mut at := 0
	for at < size {
		start := at
		mut nh := u32(2166136261)
		for part in 0 .. body_image_parts {
			if at + 4 > size {
				return idx, false
			}
			if at < base || at + 4 > base + have {
				base = at
				have = f.read_bytes_into(u64(at), mut win) or { 0 }
				if have < 4 {
					return idx, false
				}
			}
			w := at - base
			n := int(u32(win[w]) | (u32(win[w + 1]) << 8) | (u32(win[w + 2]) << 16) | (u32(win[w + 3]) << 24))
			at += 4
			if n < 0 || n > size - at {
				return idx, false
			}
			if part == 0 {
				for i in at .. at + n {
					if i >= base + have {
						base = i
						have = f.read_bytes_into(u64(i), mut win) or { 0 }
						if have < 1 {
							return idx, false
						}
					}
					nh = (nh ^ u32(win[i - base])) * u32(16777619)
				}
			}
			at += n
		}
		if at + 8 > size {
			return idx, false
		}
		at += 8
		idx << (u64(nh) << 32) | u64(u32(start))
	}
	idx.sort()
	return idx, true
}

fn body_image_read(path string) &BodyImage {
	mut bi := &BodyImage{
		path: path
	}
	if !os.exists(path) {
		return bi
	}
	idx, whole := body_image_index(path)
	if !whole {
		// a cut or torn record (two first runs appending at once), or a file
		// of an older build's records: the records after it are never read,
		// and each run would append them again — the file is removed and this
		// run writes it anew
		os.rm(path) or {}
		return bi
	}
	bi.img = body_image_map(path) or { return bi }
	bi.idx = idx
	return bi
}

// body_rec_at answers the record at AT, its bytes checked against the hash it
// ends with; none when it does not match
fn (bi &BodyImage) body_rec_at(at int) ?BodyRec {
	_, e0 := body_rec_part(bi.img, at)
	if e0 < 0 {
		return none
	}
	a1, e1 := body_rec_part(bi.img, e0)
	if e1 < 0 {
		return none
	}
	a2, e2 := body_rec_part(bi.img, e1)
	if e2 < 0 {
		return none
	}
	a3, e3 := body_rec_part(bi.img, e2)
	if e3 < 0 || e3 + 8 > bi.img.len {
		return none
	}
	mut want := u64(0)
	for i in 0 .. 8 {
		want |= u64(bi.img[e3 + i]) << (8 * i)
	}
	if hash.sum64(bi.img[at..e3], body_image_seed) != want {
		return none
	}
	return BodyRec{
		img:       bi.img[a1..e1]
		src_addr:  unsafe { tos(&u8(bi.img.data) + a2, e2 - a2) }.clone()
		code_addr: unsafe { tos(&u8(bi.img.data) + a3, e3 - a3) }.clone()
	}
}

// find answers the record kept for def NAME: a binary search of the index by
// the name's hash, the name then read in place. Its record is checked here, at
// the force that reads it, and no other record is read. One that fails its hash
// is a damaged file: the file is removed, its records are read no more, and the
// run writes it anew.
fn (mut bi BodyImage) find(name string) ?BodyRec {
	if r := bi.added[name] {
		return r
	}
	want := u64(mi_name_hash(name)) << 32
	mut lo := 0
	mut hi := bi.idx.len
	for lo < hi {
		mid := (lo + hi) / 2
		if bi.idx[mid] < want {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	for lo < bi.idx.len && bi.idx[lo] & u64(0xffffffff00000000) == want {
		at := int(u32(bi.idx[lo]))
		if body_rec_name(bi.img, at) == name {
			return bi.body_rec_at(at) or {
				os.rm(bi.path) or {}
				bi.idx = []u64{}
				return none
			}
		}
		lo++
	}
	return none
}

// has answers whether a record of def NAME is kept (mapped or appended)
fn (mut bi BodyImage) has(name string) bool {
	_ := bi.find(name) or { return false }
	return true
}

fn body_image_of(path string) &BodyImage {
	body_image_mu.lock()
	defer {
		body_image_mu.unlock()
	}
	if bi := g_body_images[path] {
		return bi
	}
	bi := body_image_read(path)
	g_body_images[path] = bi
	return bi
}

// body_image_rec answers the record kept for def NAME in the file at PATH
// (read under the lock: a force on another thread may be adding one)
fn body_image_rec(path string, name string) ?BodyRec {
	mut bi := body_image_of(path)
	body_image_mu.lock()
	defer {
		body_image_mu.unlock()
	}
	return bi.find(name)
}

// KeptDef — a forced def read from its record: the DefNode its head parses to
// (no body text and no source: `prog` is the body) and its body's program
struct KeptDef {
	def       cx.DefNode
	prog      cx.Program
	src_addr  string
	code_addr string
}

// module_def_kept answers def NAME of MOD from the record kept beside MOD's
// image, when one is kept: no text is read or parsed — the head and the body
// are decoded from the record, their strings views into the mapped file.
fn module_def_kept(mod &Module, name string) ?KeptDef {
	return module_def_kept_x(mod, name, false)
}

// module_def_kept_x is module_def_kept; with BORN the body is decoded into the collector's
// born-permanent spans (born_kept_copy, https://github.com/cx-home/v/issues/134 C1): the record
// was kept because its image reads back whole
fn module_def_kept_x(mod &Module, name string, born bool) ?KeptDef {
	path := module_body_image_path(mod)
	if path == '' {
		return none
	}
	rec := body_image_rec(path, name) or { return none }
	t := start_trace_t()
	// https://github.com/cx-home/v/issues/134 C1: with BORN the record is decoded into born-permanent
	// objects once its head names NAME (born_kept_copy); its strings stay views into the mapped file
	k := if born {
		born_kept_copy(rec.img, name) or { cx.def_kept_from_bin(rec.img) or { return none } }
	} else {
		cx.def_kept_from_bin(rec.img) or { return none }
	}
	if k.def.name != name || (k.def.has_effects && rec.src_addr == '') {
		return none
	}
	start_trace_mark('def body kept', '${mod.name}:${name}', t)
	return KeptDef{
		def:       k.def
		prog:      k.prog
		src_addr:  rec.src_addr
		code_addr: rec.code_addr
	}
}

// def_of_head is the DefNode a def's head text parses to: every field
// cx.parse_def answers for the whole text but the body, the source and the
// place of the body's end
fn def_of_head(head string) ?cx.DefNode {
	g_force_text_parses++
	d := cx.parse_def(head + '0]') or { return none }
	return cx.DefNode{
		...d
		body:     ''
		source:   none
		body_end: 0
	}
}

// module_def_head_kept is a def's DefNode without its body: from its record,
// else from its text
fn module_def_head_kept(mod &Module, name string) ?cx.DefNode {
	path := module_body_image_path(mod)
	if path != '' {
		if rec := body_image_rec(path, name) {
			// the head alone: a compile at the heat line decodes no second body
			if def := cx.def_kept_head_from_bin(rec.img) {
				if def.name == name {
					return def
				}
			}
		}
	}
	return mod.def_full(name)
}

// module_def_body_keep appends def DEF's parsed body PROG to the file beside
// MOD's image, when it is kept nowhere yet and its image reads back whole. A
// command (effects) is kept with its two addresses SRC_ADDR and CODE_ADDR, made
// from its text (command_addrs); a command without them is not kept.
fn module_def_body_keep(mod &Module, def cx.DefNode, prog cx.Program, src_addr string, code_addr string) {
	path := module_body_image_path(mod)
	src := def.source or { return }
	if path == '' || def.name == '' || def.body_start <= 0 || def.body_start > src.len
		|| (def.has_effects && src_addr == '') {
		return
	}
	sa := if def.has_effects { src_addr } else { '' }
	ca := if def.has_effects { code_addr } else { '' }
	// the head as a later force answers it: the DefNode its head text parses to
	hd := def_of_head(src[..def.body_start]) or { return }
	mut bi := body_image_of(path)
	img := cx.emit_def_kept_bin(hd, prog)
	if img.len == 0 || !body_image_whole(img) {
		return
	}
	mut rec := []u8{cap: 28 + def.name.len + img.len + sa.len + ca.len}
	cf_bytes(mut rec, def.name.bytes())
	cf_bytes(mut rec, img)
	cf_bytes(mut rec, sa.bytes())
	cf_bytes(mut rec, ca.bytes())
	h := hash.sum64(rec, body_image_seed)
	for i in 0 .. 8 {
		rec << u8(h >> (8 * i))
	}
	body_image_mu.lock()
	defer {
		body_image_mu.unlock()
	}
	if bi.has(def.name) {
		return
	}
	bi.added[def.name.clone()] = BodyRec{
		img:       img
		src_addr:  sa.clone()
		code_addr: ca.clone()
	}
	os.mkdir_all(os.dir(path)) or { return }
	mut f := os.open_append(path) or { return }
	defer {
		f.close()
	}
	f.write(rec) or {}
}

// body_image_whole: the kept image IMG reads back as the image it is (a head or
// a body the image cannot carry whole is not kept)
fn body_image_whole(img []u8) bool {
	k := cx.def_kept_from_bin(img) or { return false }
	return cx.emit_def_kept_bin(k.def, k.prog) == img
}

// body_image_forget drops the files read in this process (a test reads one
// again from disk)
fn body_image_forget() {
	body_image_mu.lock()
	g_body_images = map[string]&BodyImage{}
	body_image_mu.unlock()
}
