@[has_globals]
module code

import crypto.sha256
import hash
import os
import time

// module_image_cache.v — cx-core-code#439 piece A: the heads image of a
// bundled module (module_image.v, cx-private#2051), kept on disk for a plain
// `cx` run. A `cx build` executable carries each module's image in its
// payload; the `cx` binary carries none, so every run scanned and parsed the
// heads of every bundled module a program's [?lib]s reach (the connector's
// 1 MB text alone: 6.1 ms of a 22 ms load on box-p, and ~4 ms more for the ~29
// modules it loads). The first heads-only load of a (module text, `cx`
// executable) pair writes the image to the module cache; every later load
// reads it and decodes it, parsing nothing of the heads — the image the build
// path writes and decodes, byte for byte the same function on each side.
//
// The place holds the text's digest and the executable's identity (path, size,
// mtime): an image is decoded only by the build that wrote it, so a verdict a
// newer `cx` takes otherwise (the lazy and the self-forward verdicts the image
// carries) is never read from an older one's file. A file that is missing or
// fails its trailer hash is written again; an image of another text or
// version is ignored and the text is parsed, as before; a write that fails is
// a lost optimization only.
// CX_MODULE_IMAGE_CACHE=0 switches it off (the A/B arm); a process with no home
// has none (module_image_cache_exe_dir: a hermetic step's cleared environment);
// CX_MODULE_CACHE places it (module_cache_dir).

// g_module_image_cache_keep: the image bytes each decoded module reads in
// place for the life of the process (its spans and the heads left in the image
// point into them), by module name.
__global g_module_image_cache_keep = map[string]string{}

// g_module_image_cache_exe: the executable's identity, read once
// (g_module_image_cache_exe_read); '' when it cannot be read: then no image is
// read or written.
__global g_module_image_cache_exe = ''
__global g_module_image_cache_exe_read = false

fn module_image_cache_exe_id() string {
	if !g_module_image_cache_exe_read {
		exe := os.executable()
		g_module_image_cache_exe = if st := os.stat(exe) {
			'${exe}\x00${st.size}\x00${st.mtime}'
		} else {
			''
		}
		g_module_image_cache_exe_read = true
	}
	return g_module_image_cache_exe
}

// module_image_cache_days: an executable's image directory no process has
// read or written for this many days is removed at the next image write
// (module_image_cache_prune) — every rebuilt `cx` has its own directory, so
// without it images/ grows by a set (~0.3 MB) a build, without end.
const module_image_cache_days = 7

// module_image_cache_seed: the seed of the trailer hash (wyhash, 8 bytes LE)
// every image file ends with: a file cut short or changed after it was written
// fails it and is written again, never decoded.
const module_image_cache_seed = u64(0x439)

// g_module_image_cache_touched / _pruned: this process freshened its
// executable's directory / pruned the others (once each)
__global g_module_image_cache_touched = false
__global g_module_image_cache_pruned = false

// module_image_cache_exe_dir answers this executable's image directory,
// images/<hash of its identity and the image version>; '' when the cache is
// off or the executable cannot be identified.
fn module_image_cache_exe_dir() string {
	// the playground's wasm build has no executable and no cache directory
	$if wasm32_emcc ? {
		return ''
	}
	if os.getenv('CX_MODULE_IMAGE_CACHE') == '0' {
		return ''
	}
	exe := module_image_cache_exe_id()
	if exe == '' {
		return ''
	}
	// no home: with HOME, XDG_CACHE_HOME and CX_MODULE_CACHE unset (a hermetic
	// step's cleared environment) os.cache_dir() answers the relative '.cache'
	// — and makes it — under whatever the working directory is: an image there
	// is an output of the run nobody declared (flow's hermetic-run:
	// reason=:output-undeclared). No user cache directory, no image cache, and
	// os.cache_dir() is not asked; a CX_MODULE_CACHE the caller set is taken
	// as it is, relative or not.
	if os.getenv('CX_MODULE_CACHE') == '' && os.getenv('XDG_CACHE_HOME') == ''
		&& !os.is_abs_path(os.home_dir()) {
		return ''
	}
	root := module_cache_dir()
	return os.join_path(root, 'images',
		sha256.hexhash('${exe}\x00${module_image_version}')[..16])
}

// module_image_cache_path answers where module NAME's image of the text with
// DIGEST lives for this executable; '' when there is no such place.
fn module_image_cache_path(name string, digest string) string {
	dir := module_image_cache_exe_dir()
	if dir == '' {
		return ''
	}
	return os.join_path(dir, '${sha256.hexhash('${name}\x00${digest}')}.cxmi')
}

// module_image_cache_verified answers the image a file's bytes FILE hold —
// a view of them, no copy — or '' when its trailer hash does not match.
fn module_image_cache_verified(file string) string {
	if file.len < 8 + 9 {
		return ''
	}
	n := file.len - 8
	body := unsafe { tos(file.str, n) }
	mut want := u64(0)
	for i in 0 .. 8 {
		want |= u64(file[n + i]) << (8 * i)
	}
	if hash.sum64(unsafe { body.str.vbytes(n) }, module_image_cache_seed) != want {
		return ''
	}
	return body
}

// module_image_cache_write writes IMG and its trailer to PATH (tmp + rename:
// a reader never sees half a file), then prunes once a process.
fn module_image_cache_write(path string, img []u8) {
	os.mkdir_all(os.dir(path)) or { return }
	mut b := img.clone()
	h := hash.sum64(img, module_image_cache_seed)
	for i in 0 .. 8 {
		b << u8(h >> (8 * i))
	}
	tmp := '${path}.${os.getpid()}.tmp'
	if _ := os.write_file(tmp, b.bytestr()) {
		os.rename(tmp, path) or { os.rm(tmp) or {} }
	}
	module_image_cache_prune(os.dir(path))
}

// module_image_cache_prune removes, once a process, every other entry of
// images/ whose modification time is older than module_image_cache_days.
fn module_image_cache_prune(own string) {
	if g_module_image_cache_pruned {
		return
	}
	g_module_image_cache_pruned = true
	root := os.dir(own)
	cut := time_now_unix() - i64(module_image_cache_days) * 86400
	for e in os.ls(root) or { return } {
		p := os.join_path(root, e)
		if p == own || os.file_last_mod_unix(p) >= cut {
			continue
		}
		if os.is_dir(p) {
			os.rmdir_all(p) or {}
		} else {
			os.rm(p) or {}
		}
	}
}

// module_image_cache_fill fills a heads-only load of bundled module NAME from
// its cached image, writing the image first when there is none or the file
// fails its trailer. False — the caller parses the text — when the cache is
// off, the text has no image (module_heads_image refuses it: the parse then
// raises the load's own refusal) or the image does not decode as this text's.
fn module_image_cache_fill(name string, source string, digest string, mut mod Module) bool {
	path := module_image_cache_path(name, digest)
	if path == '' {
		return false
	}
	file := if os.exists(path) { module_image_cache_map(path) } else { '' }
	mut img := module_image_cache_verified(file)
	if img.len == 0 {
		b := module_heads_image(name, source)
		if b.len == 0 {
			return false
		}
		module_image_cache_write(path, b)
		img = b.bytestr()
	} else if !g_module_image_cache_touched {
		// a directory in use keeps a fresh time, so the prune never takes it
		g_module_image_cache_touched = true
		t := time_now_unix()
		os.utime(os.dir(path), t, t) or {}
	}
	mut h := module_heads_from_image_x(name, source, digest, unsafe { img.str.vbytes(img.len) },
		true) or {
		return false
	}
	// the map is written under the loader's parse lock: an [?async] body may
	// load a module beside the main thread
	g_module_parse_mu.@lock()
	g_module_image_cache_keep[name] = img
	g_module_parse_mu.unlock()
	mod.libs = h.libs
	mod.consts = h.consts.move()
	mod.heads = h.heads.move()
	mod.rest = h.rest
	return true
}

// module_image_cache_map maps the file at PATH read-only for the life of the
// process ('' when it cannot); where no mapping exists it is read.
fn module_image_cache_map(path string) string {
	$if windows {
		return os.read_file(path) or { '' }
	} $else {
		n := int(os.file_size(path))
		if n <= 0 {
			return ''
		}
		fd := int(C.open(&char(path.str), i32(C.O_RDONLY)))
		if fd < 0 {
			return ''
		}
		p := unsafe { C.mmap(nil, usize(n), C.PROT_READ, C.MAP_PRIVATE, fd, 0) }
		C.close(fd)
		if isize(p) == -1 {
			return ''
		}
		return unsafe { tos(&u8(p), n) }
	}
}

// time_now_unix: seconds since the epoch, for the directory times only.
// time.utc(), not time.now(): now() sets up the local zone, ~1.3 M
// instructions on macOS — +2 % of a small program's whole run, paid on every
// run that loads one bundled module (cx-core-code#439 JUDGE-439 (2) row 4).
fn time_now_unix() i64 {
	return time.utc().unix()
}

// module_bundled_digest answers the digest of bundled module NAME's text
// without reading it, or none — the caller hashes the text, as before
// (https://github.com/cx-home/cx-core-code/issues/456). A plain `cx` run has
// no carried digest (module_carried_digest answers only in a built
// executable), so load_module took sha256 over every byte of every bundled
// module a program's [?lib]s reach: the connector, audit and journal texts
// made 1.31 MB of the binary's own pages resident before the image below
// (whose file is named by that digest) could spare the parse. The digest is
// the text's, as before; it is kept in the executable's image directory beside
// the images, taken once a (text, binary) pair and read after.
// The kept digest names the content identity of the image whose bytes hold
// the text (module_image_id: the Mach-O LC_UUID, the ELF build-id), and is
// read back only by an image of that identity: the directory's own key (path,
// size, mtime in seconds) is equal for two builds whose bundled texts differ
// in a byte and not in length, and would hand the older text's digest — and
// image — to the newer binary. An image with no identity keeps nothing: the
// text is hashed. Only the binary's own copy of the text (the bundled bytes,
// by address) is answered. A kept file that is not '<identity> <length> <64
// hex>' of this image and this text's length is not used and is written
// again; the cache off (CX_MODULE_IMAGE_CACHE=0) or no directory: none.
fn module_bundled_digest(name string, source string) ?string {
	b := bundled_stdlib_source(name) or { return none }
	if b.str != source.str || b.len != source.len || source.len == 0 {
		return none
	}
	dir := module_image_cache_exe_dir()
	if dir == '' {
		return none
	}
	id := if g_module_image_id_test != '' { g_module_image_id_test } else { module_image_id(source.str) }
	if id == '' {
		return none
	}
	path := os.join_path(dir, '${sha256.hexhash('${name}\x00digest')}.digest')
	want := '${id} ${source.len} '
	if os.exists(path) {
		if kept := os.read_file(path) {
			if kept.len == want.len + 64 && kept.starts_with(want) {
				d := kept[want.len..]
				if d.bytes().all(it.is_hex_digit() && !it.is_capital()) {
					return d
				}
			}
		}
	}
	d := module_source_digest(source)
	os.mkdir_all(dir) or { return d }
	tmp := '${path}.${os.getpid()}.tmp'
	if _ := os.write_file(tmp, want + d) {
		os.rename(tmp, path) or { os.rm(tmp) or {} }
	}
	return d
}

// g_module_image_id_test: the image identity a test stands in for
// module_image_id ('' = read it), to read two builds of one path, size and
// mtime in one process.
__global g_module_image_id_test = ''
