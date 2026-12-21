@[has_globals]
module main

import os
import strings
import encoding.binary
import cx
import cli
import code

// ── cx build (cx-private#1934 slice 2, s2a; RULED: IR-1934) ─────────────────
//
// `cx build [RUN-FLAGS] PROG.cx -o OUT` writes OUT, one executable that runs
// PROG the way `cx [RUN-FLAGS] PROG.cx ARGS…` does: OUT is this cx binary with
// the program appended as a payload after its last byte, and at start-up a cx
// whose own file ends in a payload runs it instead of reading its argv as cx's
// (embedded_run_args below). The run flags given at build time (the capability
// grants, --data, --from/--to …) are recorded in the payload and applied ahead
// of the arguments OUT is started with, which all reach the program's argv.
//
// The payload, from the end of the file backwards (RULED: S2A-1934; the
// modules section and the 32-byte trailer since cx-private#1951):
//   8 bytes  magic 'CXBLD002'
//   8 bytes  little-endian length of the modules section
//   8 bytes  little-endian length of the program source
//   4 bytes  little-endian length of the build record
//   4 bytes  little-endian length of the recorded flags
//   the modules: the program's [?lib] closure, each as a 4-byte key length,
//     the key (a path-form module's path relative to the program's
//     directory, or an absolute resolver's own path; a bundled module's
//     `bundled:<resolver name>`, cx-private#2008), an 8-byte text length and
//     the text (code/module_loader.v reads them before the file system; the
//     kit's image, which embeds no module source, reads a bundled one only
//     from here)
//   the build record (`key value` lines: program, version, commit — the cx
//     that built OUT, so `OUT --version` names the head it came from — and
//     modules, the bundled modules OUT carries)
//   the flags, NUL-separated
//   the program source
// A 'CXBLD001' payload (24-byte trailer, no modules) still runs.
// On ELF the payload is appended after the file's last byte (the loader maps
// only the program headers' ranges). On Mach-O the copy's signature is
// removed, the payload is appended at the end of __LINKEDIT (padded in front
// so it ends on a 16-byte boundary) and the segment is grown over it, then
// the copy is signed ad hoc: `codesign` writes the signature right after the
// payload, so the trailer ends where LC_CODE_SIGNATURE's data begins, and
// `codesign --verify --strict` accepts the file.
//
// s2a carries no native code: the program runs on the walker and the
// compiled tree exactly as under `cx`. s2b appends C emitted from cx's own IR
// for the covered defs, linked against a static libcx.a, and keeps this
// payload (the walker fallback, exact error positions).

const cx_build_magic = 'CXBLD002'

const cx_build_magic_v1 = 'CXBLD001'

// g_embedded_argv0: the built executable's own path, the program's argv[0]
// when this cx runs a `cx build` payload; '' otherwise
__global g_embedded_argv0 string

// g_subcommands is the verb table cx_main dispatches and the help reads
// (build_subcommands, main.v). Outside the link kit init() fills it. In the
// kit (-d cx_kit) init() calls cx_cli_fill, whose weak default below fills
// it, so the kit's own cx answers every verb. The fill `cx build` writes for
// OUT is strong over it and empty: an executable runs its payload as `-e`
// and never dispatches a verb (cx_main), so `-dead_strip` drops every verb,
// its help and what only a verb reaches (cx-private#2008 slice 3).
__global g_subcommands []SubcommandSpec

// g_migrate_namespace is `cx --migrate-namespace` (run_migrate_namespace,
// main.v), filled beside the verb table: nil in OUT, whose empty fill leaves
// it, so `-dead_strip` drops the sweep (cx-private#2008).
__global g_migrate_namespace = MigrateNamespaceFn(unsafe { nil })

type MigrateNamespaceFn = fn (args []string)

fn init() {
	$if cx_kit ? {
		C.cx_cli_fill()
	} $else {
		g_subcommands = build_subcommands()
		g_migrate_namespace = run_migrate_namespace
	}
}

fn C.cx_cli_fill()

$if macos {
	#include <crt_externs.h>
}

fn C._NSGetMachExecuteHeader() voidptr

// cli_fill_every is the kit's own fill: every verb, as the CLI has.
@[export: 'cx_cli_fill']
@[weak]
fn cli_fill_every() {
	g_subcommands = build_subcommands()
	g_migrate_namespace = run_migrate_namespace
}

const cx_build_trailer = 32

const cx_build_trailer_v1 = 24

struct EmbeddedProgram {
	source  string
	flags   []string
	record  string
	modules map[string]string
	// image: the program already parsed (cx-core-code#179 piece 3), carried in
	// the modules section under code.payload_image_key; empty when absent
	image []u8
}

struct BuildTrailer {
	flen u64
	rlen u64
	slen u64
	mlen u64
	tlen u64
}

// read_trailer answers the payload's lengths from the last cx_build_trailer
// bytes of a file `size` bytes long (a 'CXBLD001' trailer is the last 24 of
// them), none when they are not a `cx build` trailer.
fn read_trailer(tail []u8, size u64) ?BuildTrailer {
	if tail.len != cx_build_trailer {
		return none
	}
	magic := tail[24..].bytestr()
	mut t := BuildTrailer{}
	if magic == cx_build_magic {
		t = BuildTrailer{
			flen: u64(binary.little_endian_u32(tail[0..4]))
			rlen: u64(binary.little_endian_u32(tail[4..8]))
			slen: binary.little_endian_u64(tail[8..16])
			mlen: binary.little_endian_u64(tail[16..24])
			tlen: cx_build_trailer
		}
	} else if magic == cx_build_magic_v1 {
		v1 := tail[8..]
		t = BuildTrailer{
			flen: u64(binary.little_endian_u32(v1[0..4]))
			rlen: u64(binary.little_endian_u32(v1[4..8]))
			slen: binary.little_endian_u64(v1[8..16])
			tlen: cx_build_trailer_v1
		}
	} else {
		return none
	}
	if t.flen + t.rlen + t.slen + t.mlen + t.tlen > size {
		return none
	}
	return t
}

// build_modules_bytes encodes the payload's modules section: each module as
// a 4-byte key length, the key, an 8-byte text length and the text, in key
// order (read_modules decodes it) — after an index entry
// (payload_modules_index_key) that holds, for each module in the same order,
// its 4-byte key length, the key, the 8-byte offset of its text in the section
// and the text's 8-byte length (cx-home/cx-core-code#268): read_modules finds
// every module from the index, in the section's first bytes, and reads no
// header between two module texts — walking them read the first page of every
// carried module's text at each start, though the run reads a few defs' bodies
fn build_modules_bytes(modules map[string]string) []u8 {
	mut mkeys := modules.keys().filter(it != payload_modules_index_key)
	mkeys.sort()
	mut index_len := 0
	for k in mkeys {
		index_len += 4 + k.len + 16
	}
	mut at := u64(4 + payload_modules_index_key.len + 8 + index_len)
	mut idx := []u8{cap: index_len}
	for k in mkeys {
		at += u64(4 + k.len + 8)
		mi_put_u32(mut idx, u32(k.len))
		idx << k.bytes()
		mi_put_u64(mut idx, at)
		mi_put_u64(mut idx, u64(modules[k].len))
		at += u64(modules[k].len)
	}
	mut mbytes := []u8{cap: int(at)}
	modules_entry(mut mbytes, payload_modules_index_key, idx)
	for k in mkeys {
		modules_entry(mut mbytes, k, modules[k].bytes())
	}
	return mbytes
}

// payload_modules_index_key: the modules section's first entry, its index
// (build_modules_bytes); no module key holds a NUL
const payload_modules_index_key = '\x00\x00modules-index'

fn mi_put_u32(mut b []u8, v u32) {
	mut x := []u8{len: 4}
	binary.little_endian_put_u32(mut x, v)
	b << x
}

fn mi_put_u64(mut b []u8, v u64) {
	mut x := []u8{len: 8}
	binary.little_endian_put_u64(mut x, v)
	b << x
}

fn modules_entry(mut b []u8, k string, text []u8) {
	mi_put_u32(mut b, u32(k.len))
	b << k.bytes()
	mi_put_u64(mut b, u64(text.len))
	b << text
}

// read_modules decodes the payload's modules section: from its index when the
// section opens with one (build_modules_bytes), else entry by entry. A module's
// text is the payload's own bytes, not a copy of them (cx-private#1934): the
// payload was read once to decode it, and a copy held every module twice for
// the life of the process; the string keeps that read alive
fn read_modules(b []u8) ?map[string]string {
	mut m := map[string]string{}
	ik := payload_modules_index_key
	if b.len >= 4 + ik.len + 8 && int(binary.little_endian_u32(b[0..4])) == ik.len
		&& unsafe { vmemcmp(&b[4], ik.str, ik.len) } == 0 {
		mut i := 4 + ik.len
		il := binary.little_endian_u64(b[i..i + 8])
		i += 8
		if il > u64(b.len - i) {
			return none
		}
		end := i + int(il)
		for i < end {
			if i + 4 > end {
				return none
			}
			kl := int(binary.little_endian_u32(b[i..i + 4]))
			i += 4
			if kl < 0 || kl > end - i - 16 {
				return none
			}
			k := b[i..i + kl].bytestr()
			i += kl
			off := binary.little_endian_u64(b[i..i + 8])
			sl := binary.little_endian_u64(b[i + 8..i + 16])
			i += 16
			if off < u64(end) || off > u64(b.len) || sl > u64(b.len) - off {
				return none
			}
			m[k] = if sl == 0 { '' } else { unsafe { tos(&b[int(off)], int(sl)) } }
		}
		return m
	}
	mut i := 0
	for i < b.len {
		if i + 4 > b.len {
			return none
		}
		kl := int(binary.little_endian_u32(b[i..i + 4]))
		i += 4
		if i + kl + 8 > b.len {
			return none
		}
		k := b[i..i + kl].bytestr()
		i += kl
		sl := int(binary.little_endian_u64(b[i..i + 8]))
		i += 8
		if sl < 0 || i + sl > b.len {
			return none
		}
		m[k] = if sl == 0 { '' } else { unsafe { tos(&b[i], sl) } }
		i += sl
	}
	return m
}

// embedded_program reads the payload `cx build` appended to this executable,
// none for a plain cx.
fn embedded_program() ?EmbeddedProgram {
	$if macos {
		img := mapped_image()
		if img.found {
			return embedded_program_mapped(img)
		}
	}
	return embedded_program_at(os.executable())
}

// MappedImage is this executable's __LINKEDIT as dyld mapped it: the file
// offsets [fileoff, fileoff + filesize) at addr, and end, where its payload
// ends (LC_CODE_SIGNATURE's data, else the segment's end). found is false when
// the image's load commands do not read as a 64-bit Mach-O with __LINKEDIT.
struct MappedImage {
	found    bool
	addr     u64
	fileoff  u64
	filesize u64
	end      u64
}

// mapped_image reads this executable's load commands from its own image
// (cx-core-code#268; _NSGetMachExecuteHeader, the slide from __TEXT): dyld mapped the whole file's segments before main, the
// payload among them — `cx build` grows __LINKEDIT over it before signing
// (macho_grow_linkedit) — so a built program's start-up reads it in place
// instead of finding, opening, measuring, reading and mapping its own file again.
fn mapped_image() MappedImage {
	$if macos {
		// the main executable's own header — not dyld's image 0, which an
		// inserted library (DYLD_INSERT_LIBRARIES) can be
		hdr := unsafe { &u8(C._NSGetMachExecuteHeader()) }
		if hdr == unsafe { nil } {
			return MappedImage{}
		}
		h := unsafe { hdr.vbytes(32) }
		if binary.little_endian_u32(h[0..4]) != macho_magic_64 {
			return MappedImage{}
		}
		ncmds := binary.little_endian_u32(h[16..20])
		sizeofcmds := int(binary.little_endian_u32(h[20..24]))
		cmds := unsafe { (hdr + 32).vbytes(sizeofcmds) }
		mut img := MappedImage{}
		mut text_vmaddr := u64(0)
		mut has_text := false
		mut sig := u64(0)
		mut off := 0
		for _ in 0 .. ncmds {
			if off + 16 > cmds.len {
				return MappedImage{}
			}
			cmd := binary.little_endian_u32(cmds[off..off + 4])
			csize := int(binary.little_endian_u32(cmds[off + 4..off + 8]))
			if csize <= 0 || off + csize > cmds.len {
				return MappedImage{}
			}
			seg := if cmd == lc_segment_64 && csize >= 72 {
				cmds[off + 8..off + 24].bytestr().trim_right('\x00')
			} else {
				''
			}
			if seg == '__TEXT' {
				text_vmaddr = binary.little_endian_u64(cmds[off + 24..off + 32])
				has_text = true
			} else if seg == '__LINKEDIT' {
				img = MappedImage{
					found:    true
					addr:     binary.little_endian_u64(cmds[off + 24..off + 32])
					fileoff:  binary.little_endian_u64(cmds[off + 40..off + 48])
					filesize: binary.little_endian_u64(cmds[off + 48..off + 56])
				}
			} else if cmd == lc_code_signature {
				sig = u64(binary.little_endian_u32(cmds[off + 8..off + 12]))
			}
			off += csize
		}
		if !img.found || !has_text {
			return MappedImage{}
		}
		// the slide: where __TEXT (the header) landed against where it was linked
		slide := u64(hdr) - text_vmaddr
		seg_end := img.fileoff + img.filesize
		return MappedImage{
			...img
			addr: img.addr + slide
			end: if sig > img.fileoff && sig <= seg_end { sig } else { seg_end }
		}
	}
	return MappedImage{}
}

// mapped_bytes answers the N bytes at file offset AT of the image, in place;
// none when they are not all inside its __LINKEDIT
fn mapped_bytes(img MappedImage, at u64, n u64) ?[]u8 {
	if at < img.fileoff || at + n > img.fileoff + img.filesize || n > u64(max_i32) {
		return none
	}
	return unsafe { (&u8(img.addr + (at - img.fileoff))).vbytes(int(n)) }
}

// embedded_program_mapped is embedded_program_at over the mapped image: the
// same trailer, the same views of the payload's bytes (they live as long as
// the process: dyld never unmaps the main executable). No trailer at the
// image's payload end: none, the same answer the file gives; bytes outside
// __LINKEDIT: the file read.
fn embedded_program_mapped(img MappedImage) ?EmbeddedProgram {
	size := img.end
	if size < cx_build_trailer {
		return none
	}
	tail := mapped_bytes(img, size - cx_build_trailer, cx_build_trailer) or {
		return embedded_program_at(os.executable())
	}
	t := read_trailer(tail, size)?
	n := t.slen + t.flen + t.rlen + t.mlen
	if t.tlen + n > size {
		return none
	}
	body := mapped_bytes(img, size - t.tlen - n, n) or {
		return embedded_program_at(os.executable())
	}
	return embedded_from_body(body, t)
}

// embedded_from_body reads the program, its flags, record, modules and image
// out of the payload body B (views, never copies)
fn embedded_from_body(body []u8, t BuildTrailer) ?EmbeddedProgram {
	src := payload_view(body, 0, int(t.slen))
	flags_text := payload_view(body, int(t.slen), int(t.flen))
	mut modules := read_modules(body[int(t.slen + t.flen + t.rlen)..]) or { return none }
	mut image := []u8{}
	if img := modules[code.payload_image_key] {
		image = unsafe { img.str.vbytes(img.len) }
		modules.delete(code.payload_image_key)
	}
	return EmbeddedProgram{
		source:  src
		flags:   if flags_text.len == 0 { []string{} } else { flags_text.split('\x00') }
		record:  payload_view(body, int(t.slen + t.flen), int(t.rlen))
		modules: modules
		image:   image
	}
}

// embedded_program_at reads the payload `cx build` appended to the file EXE.
// The payload is the file's own bytes, mapped (payload_bytes), and the program
// text, its image, its record and every module text are views of them, never
// copies (cx-private#2068): a built executable's start-up allocated its whole
// payload on the collector's heap and copied the program and its image out of
// it again — n-body's six modules, their heads images and its program image,
// read before a line ran and counted toward the first collection's goal.
fn embedded_program_at(exe string) ?EmbeddedProgram {
	mut f := os.open(exe) or { return none }
	defer {
		f.close()
	}
	size := payload_end(mut f, os.file_size(exe))
	if size < cx_build_trailer {
		return none
	}
	mut tail := []u8{len: cx_build_trailer}
	f.read_bytes_into(size - cx_build_trailer, mut tail) or { return none }
	t := read_trailer(tail, u64(size)) or { return none }
	body := payload_bytes(mut f, size - t.tlen - t.slen - t.flen - t.rlen - t.mlen, int(t.slen +
		t.flen + t.rlen + t.mlen)) or { return none }
	return embedded_from_body(body, t)
}

// payload_view is the string of N bytes of the payload B at AT, in place.
fn payload_view(b []u8, at int, n int) string {
	return if n == 0 { '' } else { unsafe { tos(&b[at], n) } }
}

// payload_bytes answers the N payload bytes of F at offset AT. On macOS and
// Linux they are the file's pages, mapped private (copy on write, so a stray
// write can never reach the file) and never unmapped: every string read from
// them lives as long as the process, and the collector neither owns nor counts
// them. Elsewhere, and when the mapping is refused, they are read onto the heap
// as before.
fn payload_bytes(mut f os.File, at u64, n int) ?[]u8 {
	if n == 0 {
		return []u8{}
	}
	$if macos || linux {
		page := u64(os.page_size())
		base := at & ~(page - 1)
		delta := int(at - base)
		p := unsafe { C.mmap(nil, usize(n + delta), C.PROT_READ | C.PROT_WRITE, C.MAP_PRIVATE, f.fd,
			isize(base)) }
		if isize(p) != -1 && p != unsafe { nil } {
			return unsafe { (&u8(p) + delta).vbytes(n) }
		}
	}
	mut body := []u8{len: n}
	f.read_bytes_into(at, mut body) or { return none }
	return body
}

// print_embedded_version is `OUT --version` for a `cx build` executable: the
// build record (the program and the cx head that built it), then the cx
// version block of the runtime it carries.
fn print_embedded_version(ep EmbeddedProgram) {
	for line in ep.record.split_into_lines() {
		k := line.all_before(' ')
		v := line.all_after_first(' ')
		println('${k:-8} ${v}')
	}
	println('')
	print_version()
}

const macho_magic_64 = u32(0xfeedfacf)
const lc_segment_64 = u32(0x19)
const lc_code_signature = u32(0x1d)

// payload_end answers the offset a `cx build` payload ends at in an executable
// `size` bytes long: on a signed Mach-O, where LC_CODE_SIGNATURE's data
// begins (the payload sits just before the signature, inside __LINKEDIT);
// otherwise the file's end.
fn payload_end(mut f os.File, size u64) u64 {
	mut hdr := []u8{len: 32}
	f.read_bytes_into(0, mut hdr) or { return size }
	if binary.little_endian_u32(hdr[0..4]) != macho_magic_64 {
		return size
	}
	ncmds := binary.little_endian_u32(hdr[16..20])
	sizeofcmds := binary.little_endian_u32(hdr[20..24])
	if u64(sizeofcmds) + 32 > size {
		return size
	}
	mut cmds := []u8{len: int(sizeofcmds)}
	f.read_bytes_into(32, mut cmds) or { return size }
	mut off := 0
	for _ in 0 .. ncmds {
		if off + 16 > cmds.len {
			break
		}
		cmd := binary.little_endian_u32(cmds[off..off + 4])
		csize := int(binary.little_endian_u32(cmds[off + 4..off + 8]))
		if cmd == lc_code_signature {
			dataoff := u64(binary.little_endian_u32(cmds[off + 8..off + 12]))
			return if dataoff <= size { dataoff } else { size }
		}
		if csize <= 0 {
			break
		}
		off += csize
	}
	return size
}

// macho_grow_linkedit grows a 64-bit Mach-O's __LINKEDIT segment (the last
// in the file) to end at the file's end, so the payload appended to it is
// inside a segment when `codesign` signs the file.
fn macho_grow_linkedit(mut b []u8) ! {
	if b.len < 32 || binary.little_endian_u32(b[0..4]) != macho_magic_64 {
		return error('not a 64-bit Mach-O executable')
	}
	ncmds := binary.little_endian_u32(b[16..20])
	mut off := 32
	for _ in 0 .. ncmds {
		cmd := binary.little_endian_u32(b[off..off + 4])
		csize := int(binary.little_endian_u32(b[off + 4..off + 8]))
		if cmd == lc_segment_64 && b[off + 8..off + 24].bytestr().trim_right('\x00') == '__LINKEDIT' {
			vmsize := binary.little_endian_u64(b[off + 32..off + 40])
			fileoff := binary.little_endian_u64(b[off + 40..off + 48])
			filesize := u64(b.len) - fileoff
			grown := (filesize + 0x3fff) & ~u64(0x3fff)
			binary.little_endian_put_u64(mut b[off + 32..off + 40], if grown > vmsize {
				grown
			} else {
				vmsize
			})
			binary.little_endian_put_u64(mut b[off + 48..off + 56], filesize)
			return
		}
		if csize <= 0 {
			break
		}
		off += csize
	}
	return error('no __LINKEDIT segment')
}

@[noreturn]
fn build_fail(msg string) {
	eprintln('cx build: ${msg}')
	exit(1)
}

fn build_usage_exit(msg string) {
	eprintln('cx build: ${msg}')
	eprintln('usage: cx build [--native [--native-only]] [RUN-FLAGS] PROG.cx -o OUT [-- ARG...]')
	exit(2)
}

// ── cx build --native (cx-private#1934 s2b, RULED: S2A-1934) ──────────────
//
// The native tier (code/native_backend_notd_wasm32_emcc.v) generates C for a hot
// compiled def, specialised on the shapes its arguments arrive with. --native
// runs PROG once under the build's run flags with the tier synchronous and
// CX_NATIVE_EMIT set (the training run), compiles every source it generated
// with cxn_main renamed to cxn_<key>, writes a table object whose
// cxn_aot_lookup answers each key's function, and links them with this cx's
// link kit (native-kit/ beside this binary, from `make cli-kit`, or
// CX_NATIVE_KIT): libcx-cli.a, cx's own C compiled once, and link.args. The
// result is the image the payload is appended to. It needs a C compiler ($CC,
// else cc) but no V and no cx source. OUT runs the linked functions with no
// compiler and no cache; a call whose shapes the training run did not see
// takes the tier's normal path. The training run's output is discarded, so a
// program with effects runs them at build time under the flags given.
// build_kit_dir answers the link kit an executable is made from: CX_NATIVE_KIT,
// else beside this cx, or this cx is the kit's own (make cli-kit's
// target/native-kit/cx). The kit's image and archive embed no module source
// (-d cx_no_embedded_sources, cx-private#2008), so what an executable carries
// is its program's import closure, in the payload, and nothing else. Both
// forms link OUT's image from the kit (build_link_image), with a fill that
// registers only the platform packs the closure needs (build_closure_fill),
// so both need a C compiler ($CC, else cc).
fn build_kit_dir() string {
	here := os.dir(os.executable())
	return os.getenv_opt('CX_NATIVE_KIT') or {
		if os.exists(os.join_path(here, 'libcx-cli.a')) {
			here
		} else {
			os.join_path(here, build_kit_name())
		}
	}
}

// build_kit_name answers the kit directory a cx looks for beside it: a
// columnar cx (make columnar-cx's cx-columnar) links from native-kit-col,
// which make columnar-cx builds with the same -d flags, every other cx from
// native-kit (cx-private#2025).
fn build_kit_name() string {
	$if cxstore_columnar ? {
		return 'native-kit-col'
	}
	return 'native-kit'
}

// build_binary_backends answers the store and database backends this cx was
// built with: -d flags whose code OUT runs only if its kit was built with them
// too (cx-private#2025).
fn build_binary_backends() []string {
	mut b := []string{}
	$if cxstore_columnar ? {
		b << 'cxstore_columnar'
	}
	$if cx_arrow_files ? {
		b << 'cx_arrow_files'
	}
	$if cx_db_pg ? {
		b << 'cx_db_pg'
	}
	$if cx_db_mysql ? {
		b << 'cx_db_mysql'
	}
	return b
}

// build_kit_missing answers the backends in `have` that a kit's recorded -d
// flags (kit.dflags, written by make cli-kit) lack; a kit with no record
// carries none.
fn build_kit_missing(have []string, kit_dflags string) []string {
	f := kit_dflags.fields()
	mut d := map[string]bool{}
	for i, w in f {
		if w == '-d' && i + 1 < f.len {
			d[f[i + 1].all_before('=')] = true
		}
	}
	mut miss := []string{}
	for h in have {
		if h !in d {
			miss << h
		}
	}
	return miss
}

// build_kit_check refuses a kit that lacks a backend this cx carries: the
// training run would land under this cx and OUT would refuse the same calls at
// run time (CXER1100) after a build that exited 0 (cx-private#2025).
fn build_kit_check(kit string) {
	have := build_binary_backends()
	if have.len == 0 {
		return
	}
	missing := build_kit_missing(have, os.read_file(os.join_path(kit, 'kit.dflags')) or { '' })
	if missing.len > 0 {
		build_fail('the link kit at ${kit} lacks backends this cx carries (${missing.join(', ')}), so OUT would refuse them at run time (cx-private#2025); make columnar-cx writes cx-columnar\'s kit (target/native-kit-col), or CX_NATIVE_KIT names a kit built with the same -d flags')
	}
}

// build_arrow_shim_name answers the Arrow file shim's library name on this system
// (cx-platform-reference#15): the name cx-core-data's lazy Arrow file module loads.
fn build_arrow_shim_name() string {
	$if macos {
		return 'libcx_arrow_shim.dylib'
	}
	$if windows {
		return 'libcx_arrow_shim.dll'
	}
	return 'libcx_arrow_shim.so'
}

// build_arrow_shim_source answers the shim the building cx loads, in the order the lazy
// Arrow file module finds it (arrow_shim_path): ENV_SHIM ($CX_ARROW_SHIM), else beside EXE,
// else EXE's target/, else ../lib; '' when none is there (cx-platform-reference#15).
fn build_arrow_shim_source(env_shim string, exe string) string {
	if env_shim != '' {
		return if os.exists(env_shim) { env_shim } else { '' }
	}
	name := build_arrow_shim_name()
	d := os.dir(exe)
	for cand in [os.join_path(d, name), os.join_path(d, 'target', name),
		os.join_path(d, '..', 'lib', name)] {
		if os.exists(cand) {
			return cand
		}
	}
	return ''
}

// build_place_arrow_shim writes SHIM beside OUT, under the shim's library name (OUT loads it
// from its own directory), and answers the path written; '' when there is no shim or OUT's
// directory already holds this very file (cx-platform-reference#15). A different file there (a
// shim of another build) is replaced by the building cx's own.
fn build_place_arrow_shim(shim string, out string) !string {
	if shim == '' {
		return ''
	}
	dst := os.join_path(os.dir(os.real_path(out)), build_arrow_shim_name())
	if os.exists(dst) && os.real_path(dst) == os.real_path(shim) {
		return ''
	}
	os.cp(shim, dst)!
	return dst
}

// build_ship_arrow_shim: a cx built with -d cx_arrow_lazy (make columnar-cx's cx-columnar)
// writes OUT with nothing of Arrow linked; OUT loads the shim on its first Parquet or Arrow IPC
// file, from beside it. The build writes the shim it would load itself beside OUT, so an OUT
// written anywhere reads and writes those files (cx-platform-reference#15, piece 3).
fn build_ship_arrow_shim(out string) {
	src := build_arrow_shim_source(os.getenv('CX_ARROW_SHIM'), os.executable())
	if src == '' {
		eprintln('cx build: no Arrow file shim (${build_arrow_shim_name()}) beside ${os.executable()} or in \$CX_ARROW_SHIM: ${out} reads and writes no Parquet or Arrow IPC file until one is beside it')
		return
	}
	build_place_arrow_shim(src, out) or {
		build_fail('cannot write the Arrow file shim beside ${out}: ${err.msg()}')
	}
}

fn build_native_train(prog string, flags []string, train []string, mbytes []u8, work string, native_only bool) {
	kit := build_kit_dir()
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || !os.exists(os.join_path(kit, 'link.args')) {
		build_fail('--native: no link kit at ${kit} (`make cli-kit` writes it; CX_NATIVE_KIT names another)')
	}
	emit := os.join_path(work, 'emit')
	os.mkdir_all(emit) or { build_fail('cannot create ${emit}: ${err.msg()}') }
	mut cmd := 'env CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit)}'
	// --native-only asks for native code or no executable: its training run
	// generates with the host-bound rule off. The rule (cx-core-code#371) is a
	// cost heuristic for the default tier; it refused `strings:to-int` (one host
	// call, no native operation), and the check below then refused every
	// program whose top-level form calls it, the ten Benchmarks Game programs
	// among them (cx-core-code#423). Plain --native keeps the rule.
	if native_only {
		cmd += ' CX_NATIVE_HOSTBOUND=0'
	}
	// the training run runs PROG as OUT will: its [?lib] closure is the one
	// the build read and carries (the payload's modules section, written to
	// a file CX_BUILD_MODULES names; cx_main installs it as the run's bundled
	// modules), not the files on disk — a program's own modules are not a
	// file read, under `cx build --native` as under `cx build` and in OUT
	// (cx-private#1934; before, a path-form [?lib] was refused the read)
	if mbytes.len > 0 {
		mfile := os.join_path(work, 'modules.bin')
		os.write_file_array(mfile, mbytes) or { build_fail('cannot write ${mfile}: ${err.msg()}') }
		cmd += ' CX_BUILD_MODULES=${os.quoted_path(mfile)}'
	}
	cmd += ' ${os.quoted_path(os.executable())}'
	for f in flags {
		cmd += ' ${os.quoted_path(f)}'
	}
	train_err := os.join_path(work, 'train.err')
	cmd += ' ${os.quoted_path(prog)}'
	// the arguments after `--` reach the training run's $env:argv (cx-private#1950)
	for t in train {
		cmd += ' ${os.quoted_path(t)}'
	}
	// the training run reads the build's standard input (cx-private#2013: a
	// program that reads stdin, k-nucleotide over `fasta N`, trained on an
	// empty document); a terminal gives it none, so a build at a prompt never
	// waits on the keyboard
	stdin := if os.is_atty(0) > 0 { ' < /dev/null' } else { '' }
	cmd += ' > /dev/null 2> ${os.quoted_path(train_err)}' + stdin
	r := os.execute(cmd)
	// --native-only accepts a training run that answers an error: OUT's
	// error is graded against the walker's (build_native_only_check)
	if r.exit_code != 0 && !native_only {
		msg := (os.read_file(train_err) or { '' }).trim_space()
		build_fail('--native: the training run of ${prog} exited ${r.exit_code}: ${msg}')
	}
}

// build_native_link compiles the units the training run emitted (WORK/emit)
// and links OUT's image with FILL — read after the training run, which names
// the consts nothing reads: the fill is the kept texts' (code.module_fill_texts,
// cx-home/cx-core-code#268)
fn build_native_link(work string, fill BuildFill) string {
	kit := build_kit_dir()
	emit := os.join_path(work, 'emit')
	cc := os.getenv_opt('CC') or { 'cc' }
	mut keys := []string{}
	for f in os.ls(emit) or { []string{} } {
		if f.ends_with('.c') {
			keys << f.all_before_last('.c')
		}
	}
	keys.sort()
	mut objs := []string{}
	for k in keys {
		o := os.join_path(work, '${k}.o')
		rc := os.execute('${os.quoted_path(cc)} -O2${build_align_cflag()} -c -ffp-contract=off -fno-fast-math -w -Dcxn_main=cxn_${k} -o ${os.quoted_path(o)} ${os.quoted_path(os.join_path(emit,
			'${k}.c'))}')
		if rc.exit_code != 0 {
			build_fail('--native: cc: ${rc.output.trim_space()}')
		}
		objs << o
	}
	mut t := '#include <stdint.h>\n'
	for k in keys {
		t += 'extern int cxn_${k}();\n'
	}
	t += 'static const char cxn_aot_marker = 1;\n'
	// the seeds the training run's generation read (emit/seeds.txt): OUT
	// generates at a def's first call with the same noted answers
	seeds := os.read_file(os.join_path(emit, 'seeds.txt')) or { '' }
	t += 'const char* cxn_aot_seeds(void) { return "${c_string_escape(seeds)}"; }\n'
	// the unit records the training run wrote (emit/recs.txt): OUT links a
	// unit from its record without generating its C source (cx-private#2068)
	recs := os.read_file(os.join_path(emit, 'recs.txt')) or { '' }
	t += 'const char* cxn_aot_recs(void) { return "${c_string_escape(recs)}"; }\n'
	// the libraries the training run resolved at run time, by key and text
	// digest (emit/mods.txt): OUT runs no unit of the image when one it
	// resolves differs (code.native_module_note, cx-core-code#358)
	mods := os.read_file(os.join_path(emit, 'mods.txt')) or { '' }
	t += 'const char* cxn_aot_mods(void) { return "${c_string_escape(mods)}"; }\n'
	t += 'void* cxn_aot_lookup(uint64_t key) {\n  switch (key) {\n  case 0: return (void*)&cxn_aot_marker;\n'
	for k in keys {
		t += '  case 0x${k}ULL: return (void*)&cxn_${k};\n'
	}
	t += '  default: return 0;\n  }\n}\n'
	tc := os.join_path(work, 'cxn_table.c')
	os.write_file(tc, t) or { build_fail('cannot write ${tc}: ${err.msg()}') }
	to := os.join_path(work, 'cxn_table.o')
	rt := os.execute('${os.quoted_path(cc)} -O2 -c -o ${os.quoted_path(to)} ${os.quoted_path(tc)}')
	if rt.exit_code != 0 {
		build_fail('--native: cc: ${rt.output.trim_space()}')
	}
	objs << to
	image := build_link_image(kit, objs, fill, work)
	eprintln('cx build: --native: ${keys.len} native function(s) linked')
	return image
}

// BuildFill — what the program's closure needs of the platform's packs
// (cx-private#2008 slice 2): the packs, and the composer lines that register
// them, in the composer's order; and of code's own dispatchers (slice 2.2):
// the slots, and their installers, in the chain's order.
struct BuildFill {
	packs      []string
	lines      []string
	slots      []string
	slot_lines []string
	// the Ring-1 packs' installers (cx_ring1_fill); their names close `slots`
	ring1_lines []string
	// the codecs' installers (cx_codec_fill, cx-core-data codec.v)
	codec_lines []string
}

// build_closure_fill answers the packs the program and its import closure
// need. A pack is needed when a source calls a native of one of its families
// (`[$store-open …]`, or `$store-open` passed as a value), writes one of its
// directives (`[?http-service …]`), or imports a pkg: module (the pkg:
// resolver's pack). The scan reads every `$fam-` and `[?name` in the text, so
// it can only over-count: a pack a source names in a string or a comment is
// linked, never one it calls left out (code.md §9.2: in OUT the registered
// products are the linked ones). code's own dispatchers are chosen the same
// way, by the families of their slots (code_slots, stdlib_slots.v).
fn build_closure_fill(src string, modules map[string]string, lockfile string) BuildFill {
	mut fams := map[string]bool{}
	mut dirs := map[string]bool{}
	mut pkg := false
	mut texts := [src]
	for _, t in modules {
		texts << t
	}
	// a bundled codec's surface ([?lib 'cx-stdlib/cx'] …) is synthesized at
	// run time and not carried (build_module_closure), so its text joins the
	// scan here: its defs forward to the natives OUT must link
	// ([$cx-canonical …]; cx-core-code#247)
	mut surfaces := map[string]bool{}
	for t in texts.clone() {
		for lib in build_lib_directives(t) or { []cx.LibNode{} } {
			if lib.resolver_kind != .registered_name || lib.resolver_source in surfaces {
				continue
			}
			if surface := code.bundled_codec_surface(lib.resolver_source) {
				surfaces[lib.resolver_source] = true
				texts << surface
			}
		}
	}
	// a module resolved at run time (an https or pkg: [?lib]) is not in the
	// closure the build reads, so its natives, directives and codecs are not
	// known here: OUT is filled with every slot, pack and codec, and its
	// http-client slot carries the module transport (cx-private#2008)
	// A registered name the program's cx.lock maps to an https address
	// (lockfile.md §4.2), or an https [?lib] the lock pins, is not one: the
	// build carries its pinned bytes (build_module_closure), whose text is in
	// `modules` (https://github.com/cx-home/cx-core-code/issues/347,
	// https://github.com/cx-home/cx-core-code/issues/358).
	// Under CX_BUILD_CARRY=0 (the A/B arm) none is carried: each resolves at
	// run time, as before.
	lock_https := build_lock_https_rows(lockfile)
	carry := !build_carry_off()
	mut remote := false
	for t in texts {
		for lib in build_lib_directives(t) or { []cx.LibNode{} } {
			pinned := lib.resolver_source in lock_https
			if lib.resolver_kind == .pkg_url
				|| (lib.resolver_kind == .https_url && !(carry && pinned))
				|| (lib.resolver_kind == .registered_name && pinned && !carry) {
				remote = true
			}
		}
	}
	if remote {
		fams, dirs = code.fill_every_families()
		pkg = true
	}
	for t in texts {
		for f, _ in code.source_native_families(t) {
			fams[f] = true
		}
		for d, _ in code.source_directive_names(t) {
			dirs[d] = true
		}
		// the `~` operator's scoring is the similar slot's (g_similar_compare):
		// a closure that writes `~` anywhere links it (cx-private#2008)
		if t.contains('~') {
			fams['similar'] = true
		}
		// the cx module is the cxmod pack's (g_cx_module_env): a closure that
		// writes `cx:` anywhere links it; a `$cx-` name is a `cx` family the
		// native scan reads already (cx-private#2008)
		if t.contains('cx:') {
			fams['cx'] = true
		}
		if t.contains('pkg:') {
			pkg = true
		}
	}
	// the sched pack's cron and recur timers read time's rules through the
	// time-pure slot (sch_time): a closure that names `$sched-` links it
	// (cx-private#2008)
	if fams['sched'] {
		fams['time'] = true
	}
	packs := code.ring2_packs_needed(fams, dirs, pkg)
	// the products among them: the io carriers' pack (linked for an io
	// closure) validates no document and reads no codec (cx-private#2125 P10X)
	products := packs.filter(it != code.io_carriers_pack)
	// the schema validator's [pattern] facet test is RE2, linked with the re
	// slot (cx.schema_pattern_match): a closure that can validate against a
	// schema, or links a platform pack (the products validate documents of
	// their own), or runs beside a cx.lock that pins schemas (a typed
	// parameter, a guard or an [of T] resolves its name there), links the
	// slot (cx-private#2008)
	validates := remote || products.len > 0 || build_validates_schemas(texts)
		|| lockfile.contains('schema')
	if validates {
		fams['re'] = true
	}
	mut lines := []string{}
	for l in code.ring2_pack_lines() {
		if l.pack in packs {
			lines << l.symbol
		}
	}
	mut slots := code.code_slots_needed(fams)
	slots << code.ring1_packs_needed(fams)
	codecs := build_codecs_needed(texts, fams, products, remote)
	// code's codec hooks ride with their codecs (the xml policy parse,
	// g_codec_parse_with_opts): installed by cx_code_fill beside the slots
	mut slot_lines := code.code_slot_symbols_needed(fams)
	slot_lines << code.codec_hook_symbols(codecs)
	// the schema validator rides with the same decision (g_validate_doc …)
	slot_lines << code.validator_hook_symbols(validates)
	// the native tier's generator rides with a closure that can make a compiled
	// def (g_native_gen): any of the directives the compiled tree is made for, in
	// any source of the closure; a remote closure links it (cx-private#2008)
	mut compiles := remote
	for d in ['def', 'fn', 'loop', 'reduce', 'for', 'yield', 'par'] {
		if dirs[d] {
			compiles = true
		}
	}
	slot_lines << code.native_gen_hook_symbols(compiles)
	// the fused for-comprehension passes ride with a closure that writes [?for
	// (g_for_fused; cx-private#2008)
	slot_lines << code.for_fused_hook_symbols(remote || dirs['for'])
	// the concurrency, resilience and test directives ride with a closure that
	// writes one of them (g_dir_ext; cx-private#2008)
	slot_lines << code.dir_ext_hook_symbols(dirs, remote)
	// the program parser and lexer: every closure while OUT's payload carries
	// source text (g_program_parse; cx-home/cx-core-code#179)
	slot_lines << code.program_parse_hook_symbols()
	return BuildFill{packs, lines, slots, slot_lines, code.ring1_symbols_needed(fams), cx.codec_fill_symbols(codecs)}
}

// build_validates_schemas answers whether a closure's sources can validate a
// value against a schema (schema.md, code.md §5.4): a type guard `[:T …]` or
// an `[of T]` membership test (their schemas come from `[?cx schema=…]`
// files, `[?cx schema-inline …]` and cx.lock pins, read when the program
// starts), or any `schema` or `validate` word (`[?cx schema=…]`,
// `[?schema-register]`, register-schema, validate-against, cx:validate, the
// validate natives). Like the codec scan it can only over-count: a source
// that names one in a comment links RE2, never one that validates leaves it
// out (cx-private#2008).
fn build_validates_schemas(texts []string) bool {
	for t in texts {
		low := t.to_lower()
		if low.contains('schema') || low.contains('validate') {
			return true
		}
		mut i := 0
		for {
			at := low.index_after('[', i) or { break }
			mut j := at + 1
			for j < low.len && low[j] in [` `, `\t`, `\n`, `\r`] {
				j++
			}
			if j < low.len && low[j] == `:` {
				return true
			}
			if j + 1 < low.len && low[j] == `o` && low[j + 1] == `f`
				&& (j + 2 == low.len || !(low[j + 2].is_letter() || low[j + 2].is_digit()
				|| low[j + 2] in [`-`, `_`])) {
				return true
			}
			i = at + 1
		}
	}
	return false
}

// build_lock_https_rows answers the cx.lock rows (by module name) that map a
// name to an https address — the names the loader resolves over https
// (module_loader.v, the registered_name arm), selected as it selects them
// (the row with no version field). An unreadable lock answers none: the run
// refuses it as CXER0212 where it loads.
fn build_lock_https_rows(lockfile string) map[string]cx.ModuleLock {
	mut out := map[string]cx.ModuleLock{}
	if lockfile == '' {
		return out
	}
	lf := cx.parse_lockfile_text(lockfile) or { return out }
	for ml in lf.modules {
		if !ml.resolved.starts_with('https://') || ml.name in out {
			continue
		}
		if _ := ml.version {
			continue
		}
		out[ml.name] = ml
	}
	return out
}

// build_carry_off: CX_BUILD_CARRY=0 — the build carries no https library: a
// lock-mapped name or an https [?lib] resolves at run time (the module cache,
// else the network), as before cx-core-code#347; the A/B arm, and the case a
// native executable meets for a library it resolves at run time
// (https://github.com/cx-home/cx-core-code/issues/358)
fn build_carry_off() bool {
	return os.getenv('CX_BUILD_CARRY') == '0'
}

// build_https_carry answers the pinned bytes of a lock row for the build to
// carry (code.module_https_carry: the cache, else one GET, verified against
// the row's sri). Like cx lock, the build grants `net` for the row's host
// alone (and `env`, for SSL_CERT_FILE) for that fetch only: it fetches only
// what the lock pins (https://github.com/cx-home/cx-core-code/issues/347).
fn build_https_carry(ml cx.ModuleLock) !string {
	sri := ml.integrity or {
		return error('its cx.lock row carries no sri — required for HTTPS-resolved modules (lockfile.md §4.4) (CXER0211)')
	}
	mut host := ml.resolved.all_after('https://').all_before('/')
	if host.contains('@') {
		host = host.all_after_last('@')
	}
	code.caps_set_list(['net', 'env'])!
	code.caps_set_net_hosts([host])
	defer {
		code.caps_set_empty()
	}
	return code.module_https_carry(ml.resolved, sri)
}

// build_codecs_needed answers the codecs of the codec table (cx-core-data
// codec_fill_names; cx, the program's own syntax, is always in it) that a
// program and its closure can reach. The table is read by name: a
// `[$<codec>-…]` native, `[?lib 'cx-stdlib/<codec>']`, a codec named as data
// (`:from yaml`, `'in.toml'`). So a codec is needed when its name stands in a
// source as a word (no letter or digit on either side, any case); every codec
// when a source can name one at run time (`[$convert]`, `cx:to-format`,
// `cx:from-format`, or any `codec` word) or the closure links a platform pack
// (the products read codecs by name of their own) or resolves a module at run
// time (`remote`: an https or pkg: [?lib], whose text the build never reads);
// ast with the xsp frame codec, which encodes through it. Like the pack scan it can only over-count:
// a codec a source names in a comment is installed, never one it reads left
// out (code.md §9.2).
fn build_codecs_needed(texts []string, fams map[string]bool, packs []string, remote bool) map[string]bool {
	lows := texts.map(it.to_lower())
	every := remote || packs.len > 0 || lows.any(it.contains('convert') || it.contains('to-format')
		|| it.contains('from-format') || it.contains('codec'))
	mut out := map[string]bool{}
	for n in cx.codec_fill_names {
		if every || lows.any(build_names_word(it, n)) {
			out[n] = true
		}
	}
	if 'xsp' in fams {
		out['ast'] = true
	}
	return out
}

// build_names_word reports whether `w` stands in `t` with no letter or digit
// on either side.
fn build_names_word(t string, w string) bool {
	mut i := 0
	for i < t.len {
		at := t.index_after(w, i) or { break }
		end := at + w.len
		if (at == 0 || !build_is_word_byte(t[at - 1]))
			&& (end >= t.len || !build_is_word_byte(t[end])) {
			return true
		}
		i = at + 1
	}
	return false
}

fn build_is_word_byte(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`)
}

// build_fill_source is the C of OUT's fills: cx_code_fill, the installers of
// the slots the closure needs, in the chain's order; cx_cli_fill, empty (OUT
// dispatches no verb); cx_ring1_fill, the installers of the Ring-1 packs the
// closure needs (ring1_register.v); cx_codec_fill, the installers of the
// codecs the closure names (cx-core-data codec.v); and, when the build has
// a platform composer, cx_closure_fill, the needed composer lines in order,
// then the seal. Each is strong over the kit's weak fill of the same name,
// which installs every slot or registers every pack, so the linker keeps only
// the dispatchers and packs they call.
fn build_fill_source(fill BuildFill, composer bool) string {
	mut t := ''
	for l in fill.slot_lines {
		t += 'extern void ${l}(void);\n'
	}
	t += 'void cx_code_fill(void) {\n'
	for l in fill.slot_lines {
		t += '  ${l}();\n'
	}
	t += '}\n'
	t += 'void cx_cli_fill(void) {}\n'
	for l in fill.ring1_lines {
		t += 'extern void ${l}(void);\n'
	}
	t += 'void cx_ring1_fill(void) {\n'
	for l in fill.ring1_lines {
		t += '  ${l}();\n'
	}
	t += '}\n'
	for l in fill.codec_lines {
		t += 'extern void ${l}(void *t);\n'
	}
	t += 'void cx_codec_fill(void *t) {\n'
	for l in fill.codec_lines {
		t += '  ${l}(t);\n'
	}
	t += '}\n'
	if !composer {
		return t
	}
	for l in fill.lines {
		t += 'extern void ${l}(void);\n'
	}
	t += 'extern void cx_ring2_seal(void);\nvoid cx_closure_fill(void) {\n'
	for l in fill.lines {
		t += '  ${l}();\n'
	}
	t += '  cx_ring2_seal();\n}\n'
	return t
}

// build_sublib_link_args answers the link arguments that bind OUT's libSystem
// imports to the libraries libSystem.B.dylib re-exports them from
// (cx-core-code#268): the SDK's stub of each library libSystem.B.tbd lists
// under its re-exports, ahead of the driver's own -lSystem, and
// -dead_strip_dylibs, which keeps the load command of only those OUT imports
// from. Linked against libSystem alone, dyld binds each import at launch by
// searching libSystem's ~40 re-exported libraries: ~2.7 us an import, the
// floor's 169 imports 0.46 ms of its 2.54 ms start-up (the Go twin's 2.08).
// No SDK (xcrun fails) or no stub: nothing, and OUT links as before.
fn build_sublib_link_args() string {
	r := os.execute('xcrun --show-sdk-path')
	if r.exit_code != 0 {
		return ''
	}
	sdk := r.output.trim_space()
	tbd := os.read_file(os.join_path(sdk, 'usr', 'lib', 'libSystem.B.tbd')) or { return '' }
	mut args := ''
	mut seen := map[string]bool{}
	for part in tbd.split("'") {
		if !part.starts_with('/usr/lib/system/') || !part.ends_with('.dylib') || part in seen {
			continue
		}
		seen[part] = true
		stub := os.join_path(sdk, part.all_before_last('.dylib').trim_left('/') + '.tbd')
		if os.exists(stub) {
			args += ' ${os.quoted_path(stub)}'
		}
	}
	if args == '' {
		return ''
	}
	return args + ' -Wl,-dead_strip_dylibs'
}

// build_link_image links OUT's image from the kit's object, `objs` and the
// closure's fill, dropping every function nothing reaches (-dead_strip;
// --gc-sections over the kit's per-function sections on Linux).
fn build_link_image(kit string, objs []string, fill BuildFill, work string) string {
	lib := os.join_path(kit, 'libcx-cli.a')
	largs := os.join_path(kit, 'link.args')
	if !os.exists(lib) || !os.exists(largs) {
		build_fail('no link kit at ${kit} (`make cli-kit` writes it; CX_NATIVE_KIT names another)')
	}
	cc := os.getenv_opt('CC') or { 'cc' }
	image := os.join_path(work, 'image')
	gc := $if macos { '-Wl,-dead_strip' } $else { '-Wl,--gc-sections' }
	mut link := '${os.quoted_path(cc)} ${gc} -o ${os.quoted_path(image)}'
	// a build with no platform composer (no pack lines: the cli profile
	// without xap) has no cx_closure_fill to supply; code's cx_code_fill is
	// in every kit
	fc := os.join_path(work, 'cx_fill.c')
	os.write_file(fc, build_fill_source(fill, code.ring2_pack_lines().len > 0)) or {
		build_fail('cannot write ${fc}: ${err.msg()}')
	}
	fo := os.join_path(work, 'cx_fill.o')
	// CX_BUILD_FILL_CFLAGS: flags the fill is compiled with besides -O2 — make
	// cli-order's training (cx-private#2063) builds the floor from the coverage
	// kit with the kit's coverage flags, so the fills OUT enters at its start
	// (cx_ring1_fill, cx_code_fill, …) are in the trained order too
	fill_cflags := os.getenv('CX_BUILD_FILL_CFLAGS')
	rf := os.execute('${os.quoted_path(cc)} -O2 ${fill_cflags} -c -o ${os.quoted_path(fo)} ${os.quoted_path(fc)}')
	if rf.exit_code != 0 {
		build_fail('cc: ${rf.output.trim_space()} (cx build links OUT from the kit: it needs a C compiler; CC names one)')
	}
	// https://github.com/cx-home/cx-private/issues/2052: the kit's hot literals
	// (kit.strings.o: `make cli-kit` compiles vcx/kit.strings.c, the string
	// literals a built program reads at its start, as `make kit-strings`
	// trained them) are the link's first object — ld64 keeps a literal at
	// the place of the first object that names it, so the read ones lie on a
	// few pages of __TEXT,__cstring instead of across all of it (fasta's
	// built program read 963 of them, 38 KB, on 18 of the section's 20
	// pages). Mach-O's linker only; CX_NATIVE_STRINGS=0 links without it
	// (the A/B arm, and what the trainer traces).
	$if macos {
		hot := os.join_path(kit, 'kit.strings.o')
		if os.exists(hot) && os.getenv('CX_NATIVE_STRINGS') != '0' {
			link += ' ${os.quoted_path(hot)}'
		}
	}
	link += ' ${os.quoted_path(fo)}'
	for o in objs {
		link += ' ${os.quoted_path(o)}'
	}
	link += ' ${os.quoted_path(lib)} @${os.quoted_path(largs)}'
	// cx-private#1934 / cx-core-code#145: the kit's cli.order (`make cli-kit` copies
	// the cli's training order beside libcx-cli.a) lays the functions a run
	// enters together in OUT's image, as in the cli's: fewer code pages
	// resident. Mach-O's linker only; CX_NATIVE_ORDER=0 links without it (the
	// A/B arm).
	$if macos {
		order := os.join_path(kit, 'cli.order')
		if os.exists(order) && os.getenv('CX_NATIVE_ORDER') != '0' {
			// https://github.com/cx-home/cx-private/issues/2052: the kit's
			// data order (data.order: `make cli-kit` copies vcx/kit.data.order,
			// the globals a built program touches at its start, as `make
			// kit-strings` trained them) follows the functions in the one
			// order file the linker takes, so those globals lie together in
			// __DATA instead of a few to a page across its 1.8 MB.
			// CX_NATIVE_DATA_ORDER=0 links in the functions' order alone.
			mut of := order
			data := os.join_path(kit, 'data.order')
			if os.exists(data) && os.getenv('CX_NATIVE_DATA_ORDER') != '0' {
				both := os.join_path(work, 'order')
				fns := os.read_file(order) or { '' }
				globals := os.read_file(data) or { '' }
				if fns != '' && globals != '' {
					os.write_file(both, fns + globals) or {}
					if os.exists(both) {
						of = both
					}
				}
			}
			link += ' -Wl,-order_file,${os.quoted_path(of)}'
		}
		// cx-core-code#268: OUT's libSystem imports name the libraries that
		// implement them; CX_NATIVE_SUBLIBS=0 links libSystem alone (the A/B arm)
		if os.getenv('CX_NATIVE_SUBLIBS') != '0' {
			link += build_sublib_link_args()
		}
		// cx-core-code#268: OUT asks for the evaluation stack at exec (LC_MAIN's
		// stacksize) and runs its program on its main thread (main.v), not on a
		// thread started with that stack; CX_NATIVE_MAIN_STACK=0 links without
		// it (the A/B arm: the thread, as before)
		if os.getenv('CX_NATIVE_MAIN_STACK') != '0' {
			link += ' -Wl,-stack_size,0x${u64(code.cx_eval_stack_bytes).hex()}'
		}
		// cx-core-code#268: OUT's fixups are the rebase/bind opcodes, not
		// chained fixups — a chained page's fixups are read from the page
		// itself, so dyld paged in every __DATA page holding one at each
		// launch (6-9 page-ins before main; the Go twin 0; the floor's
		// start-up -2 % without them); CX_NATIVE_FIXUP_CHAINS=1 links with
		// chained fixups (the A/B arm)
		if os.getenv('CX_NATIVE_FIXUP_CHAINS') != '1' {
			link += ' -Wl,-no_fixup_chains'
		}
	}
	rl := os.execute(link)
	if rl.exit_code != 0 {
		build_fail('link: ${rl.output.trim_space()}')
	}
	$if macos {
		build_drop_unused_libcxx(link, image, largs, work)
	}
	os.execute('strip ${os.quoted_path(image)}')
	return image
}

// build_drop_unused_libcxx relinks IMAGE without the kit's -lc++ when OUT
// imports nothing from it (cx-core-code#268): the kit's re2 objects are
// loaded from their archive by a reference the cli's regex code makes, so ld
// resolves their C++ calls against libc++ and keeps its load command although
// -dead_strip removed every one of them (-dead_strip_dylibs drops only a
// library nothing resolved against): each launch then maps libc++ and runs its
// initializers for nothing (~10-20 us; -delay-lc++ is refused: libc++ has
// weak-def exports). The relink leaves those dead references unresolved
// (-undefined dynamic_lookup; chained fixups refuse it, so not under
// CX_NATIVE_FIXUP_CHAINS=1) and is kept only when its imports are exactly
// the first link's: a program that calls into libc++ (regex) keeps it.
// CX_NATIVE_LIBCXX=1 links as before (the A/B arm).
fn build_drop_unused_libcxx(link string, image string, largs string, work string) {
	if os.getenv('CX_NATIVE_LIBCXX') == '1' || os.getenv('CX_NATIVE_FIXUP_CHAINS') == '1' {
		return
	}
	lines := os.read_lines(largs) or { return }
	if '-lc++' !in lines {
		return
	}
	first := build_image_imports(image) or { return }
	for imp in first {
		if imp.contains('(from libc++') {
			return
		}
	}
	nlargs := os.join_path(work, 'link-nocxx.args')
	os.write_file(nlargs, lines.filter(it != '-lc++').join('\n') + '\n') or { return }
	image2 := image + '-nocxx'
	link2 := link.replace('-o ${os.quoted_path(image)}', '-o ${os.quoted_path(image2)}').replace('@${os.quoted_path(largs)}',
		'@${os.quoted_path(nlargs)}') + ' -Wl,-undefined,dynamic_lookup'
	if os.execute(link2).exit_code != 0 {
		return
	}
	second := build_image_imports(image2) or { return }
	if second != first {
		return
	}
	os.mv(image2, image) or {}
}

// build_image_imports answers the imports IMAGE binds at launch, each as
// `<symbol>  (from <library>)` (`dyld_info -imports`, without the ordinals
// and the header line); none when dyld_info is not there
fn build_image_imports(image string) ?[]string {
	r := os.execute('dyld_info -imports ${os.quoted_path(image)}')
	if r.exit_code != 0 {
		return none
	}
	mut imps := []string{}
	for line in r.output.split_into_lines() {
		if !line.contains('(from ') {
			continue
		}
		imps << line.trim_space().all_after('  ').trim_space()
	}
	imps.sort()
	return imps
}

fn run_build(args []string) {
	mut flags := []string{}
	mut prog := ''
	mut out := ''
	mut native := false
	mut native_only := false
	mut train := []string{}
	mut train_given := false
	mut i := 0
	for i < args.len {
		a := args[i]
		if prog == '' && a == '--native' {
			native = true
			i++
			continue
		}
		if prog == '' && a == '--native-only' {
			native_only = true
			i++
			continue
		}
		if a == '-o' || a == '--output' {
			if i + 1 >= args.len {
				build_usage_exit('${a} needs a path')
			}
			out = args[i + 1]
			i += 2
			continue
		}
		if a.starts_with('--output=') {
			out = a.all_after('=')
			i++
			continue
		}
		if prog == '' && a.starts_with('-') {
			if a == '-e' || a == '--expression' || a == '-' {
				build_usage_exit('the program is a file: ${a} is not accepted')
			}
			flags << a
			i++
			continue
		}
		if prog == '' {
			prog = a
			i++
			continue
		}
		// `--` after the program: the rest are the --native training run's
		// arguments (cx-private#1950); OUT takes its own at run time
		if a == '--' {
			train_given = true
			train << args[i + 1..]
			break
		}
		build_usage_exit('unexpected argument `${a}` after the program')
	}
	if prog == '' {
		build_usage_exit('no program given')
	}
	if out == '' {
		build_usage_exit('no output given (-o OUT)')
	}
	if native_only && !native {
		build_usage_exit('--native-only checks a --native build: without --native nothing runs native')
	}
	if train_given && !native {
		build_usage_exit('`-- ARG...` gives the --native training run its arguments; without --native there is no training run')
	}
	src := os.read_file(prog) or {
		eprintln('cx build: cannot read ${prog}: ${err.msg()}')
		exit(1)
	}
	// a program that does not parse is refused here, not at the built binary's
	// first run
	// with the run's own sentence (cx-private#2049)
	cx.parse_program(src) or {
		eprintln('cx build: ${prog}: ${code.program_parse_refusal(err).msg()}')
		exit(1)
	}
	// the image is the link kit's cx (cx-private#2008), which embeds no module
	// source: OUT holds the program's import closure, in its payload, and no
	// other module. --native: the kit relinked with the program's native
	// functions (build_native_train below)
	// the program's own modules travel with it (cx-private#1951), and the
	// bundled modules it imports, whose sources the kit's image does not embed
	// (cx-private#2008); the record names those, so `OUT --version` says what
	// is in OUT
	// a [?lib] the run refuses refuses the build with the run's sentence
	// (cx-private#2049)
	build_lib_check(prog, src) or { build_fail(err.msg()) }
	mut modules := build_module_closure(prog, src) or { build_fail(err.msg()) }
	// the image is linked from the link kit (cx-private#2008): the kit's
	// object, which embeds no module source, with a fill that registers only
	// the platform packs the closure needs, so OUT holds no product its
	// program never reaches. --native adds the program's native functions
	// (build_native_train)
	kit := build_kit_dir()
	build_kit_check(kit)
	// the program's cx.lock, read where its run reads it (module_lock_load)
	lockfile := os.read_file(os.join_path(os.dir(os.real_path(prog)), 'cx.lock')) or { '' }
	// the fill is read below, from the texts OUT can run (code.module_fill_texts)
	texts0 := modules.clone()
	// the https libraries carried (build_module_closure) load under the
	// build's pins: the lock travels with them (https://github.com/cx-home/cx-core-code/issues/347)
	carries_https := modules.keys().any(it.starts_with(code.payload_https_prefix))
	if carries_https {
		modules[code.payload_lock_key] = lockfile
	}
	mut fill_narrow := false
	mut fill_keep := map[string][]string{}
	mut fill_unread := map[string][]string{}
	// the natives the program calls, as this cx knows them (cx-private#2049):
	// OUT, and the --native training run, know a native from the module
	// texts they carry, and a native of a module the program does not import
	// is a callable all the same
	natives := build_native_names(src, modules)
	if natives.len > 0 {
		modules[code.payload_natives_key] = natives.join('\n')
	}
	// the program file's directory: OUT roots its carried modules there and
	// names them as cx does (cx-private#2049)
	if modules.keys().any(!it.starts_with('bundled:') && !it.starts_with('\x00')) {
		modules[code.payload_program_dir_key] = os.dir(os.real_path(prog))
	}
	// the defs of each carried module the program can name: OUT's module
	// scopes register those (code/module_keep.v, cx-private#2052)
	// (not when an https library is carried: its text is no root of the kept
	// set, so a module only it calls would lose defs it needs)
	keep_rows := if carries_https {
		?map[string][]string(none)
	} else {
		code.module_kept_defs(src, modules)
	}
	if keep := keep_rows {
		fill_narrow = true
		fill_keep = keep.clone()
		if keep.len > 0 {
			modules[code.payload_keep_key] = code.module_keep_encode(keep)
			// and their texts, next to the index (cx-home/cx-core-code#268)
			dt := code.module_kept_texts(keep, modules)
			if dt != '' {
				modules[code.payload_def_texts_key] = dt
			}
		}
	}
	work := '${out}.cxlink-${os.getpid()}'
	os.mkdir_all(work) or { build_fail('cannot create ${work}: ${err.msg()}') }
	defer {
		os.rmdir_all(work) or {}
	}
	// each carried module's heads, already parsed (module_image.v,
	// cx-private#2051): OUT loads the module from the image, parsing nothing
	for k, text in modules.clone() {
		if k.starts_with('\x00') {
			continue
		}
		mname := if k.starts_with('bundled:') { k.all_after('bundled:') } else { k }
		img := code.module_heads_image(mname, text)
		if img.len > 0 {
			modules[code.module_image_prefix + k] = img.bytestr()
		}
	}
	// the payload's modules section (read_modules decodes it): OUT's, and the
	// --native training run's (build_native_train)
	mut mbytes := build_modules_bytes(modules)
	if native {
		build_native_train(prog, flags, train, mbytes, work, native_only)
	}
	// the values of the pure consts the --native training run evaluated
	// (code/const_fold.v, cx-home/cx-core-code#268): OUT binds them, not
	// parsing and evaluating them where their module loads
	if native {
		if cc := os.read_file(os.join_path(work, 'emit', 'consts.bin')) {
			if cc.len > 0 {
				modules[code.payload_consts_key] = cc
				mbytes = build_modules_bytes(modules)
			}
		}
		// the consts nothing reads (code/const_unread.v): the training run
		// named the ones whose evaluation is without effect; the kept names
		// are closed again with those as roots only once named, and OUT
		// neither evaluates the rest nor registers the defs only they name
		if pc := os.read_file(os.join_path(work, 'emit', 'pure-consts.txt')) {
			pure := code.const_unread_decode(pc)
			if pure.len > 0 && !code.const_unread_build_off() && !carries_https {
				mut texts := map[string]string{}
				for k, v in modules {
					if !k.starts_with('\x00') {
						texts[k] = v
					}
				}
				if keep, unread := code.module_kept_defs_unread(src, texts, pure) {
					if unread.len > 0 {
						fill_keep = keep.clone()
						fill_unread = unread.clone()
						modules.delete(code.payload_keep_key)
						modules.delete(code.payload_def_texts_key)
						if keep.len > 0 {
							modules[code.payload_keep_key] = code.module_keep_encode(keep)
							dt := code.module_kept_texts(keep, texts)
							if dt != '' {
								modules[code.payload_def_texts_key] = dt
							}
						}
						modules[code.payload_unread_consts_key] = code.module_keep_encode(unread)
						mbytes = build_modules_bytes(modules)
					}
				}
			}
		}
		// the builtin purity rows its start-up reads (code/purity_carry.v):
		// OUT answers them, not building the closed table
		if pr := os.read_file(os.join_path(work, 'emit', 'purity.txt')) {
			if pr.len > 0 {
				modules[code.payload_purity_key] = pr
				mbytes = build_modules_bytes(modules)
			}
		}
	}
	// the packs, slots and codecs OUT links: those the texts it can run name —
	// the program, each carried module's kept defs and the top-level forms it
	// evaluates (code.module_fill_texts; every text whole when a def can be
	// named at run time, and under CX_KEEP_ALIAS=0; cx-home/cx-core-code#268)
	fill := build_closure_fill(src, if fill_narrow && !code.keep_alias_build_off() {
		code.module_fill_texts(texts0, fill_keep, fill_unread)
	} else {
		texts0
	}, lockfile)
	exe := if native {
		build_native_link(work, fill)
	} else {
		build_link_image(kit, []string{}, fill, work)
	}
	flags_text := flags.join('\x00')
	mut bundled := modules.keys().filter(it.starts_with('bundled:')).map(it.all_after('bundled:'))
	bundled.sort()
	record := 'program ${os.file_name(prog)}\nversion ${cli.version_headline(version, cx_release,
		cx_commit)}\ncommit ${cx_commit}\nmodules ${if bundled.len == 0 { '(none)' } else { bundled.join(' ') }}\npacks ${if fill.packs.len == 0 { '(none)' } else { fill.packs.join(' ') }}\nbuiltins ${if fill.slots.len == 0 { '(none)' } else { fill.slots.join(' ') }}\n'
	// OUT's modules section also carries the program already parsed
	// (cx-core-code#179 piece 3), under a key no module has: OUT runs it
	// without parsing its text (code/program_payload.v)
	img := code.payload_program_image(src)
	obytes := if img.len == 0 {
		mbytes
	} else {
		mut omods := modules.clone()
		omods[code.payload_image_key] = img.bytestr()
		build_modules_bytes(omods)
	}
	payload := build_payload_bytes(src, flags_text, record, obytes)
	tmp := '${out}.cxbuild-${os.getpid()}'
	os.cp(exe, tmp) or { build_fail('cannot write ${tmp}: ${err.msg()}') }
	defer {
		os.rm(tmp) or {}
	}
	$if macos {
		// every codesign child of a cx process runs in one of the box's 2
		// sign slots (cx-private#2088: native_tcc_sign_box_test)
		mut slot := code.sign_slot_take()
		r := os.execute('codesign --remove-signature ${os.quoted_path(tmp)}')
		slot.release()
		if r.exit_code != 0 {
			build_fail('codesign --remove-signature: ${r.output.trim_space()}')
		}
	}
	mut data := os.read_bytes(tmp) or { build_fail('cannot read ${tmp}: ${err.msg()}') }
	$if macos {
		// the payload ends on a 16-byte boundary, where codesign puts the signature
		pad := (16 - (data.len + payload.len) % 16) % 16
		for _ in 0 .. pad {
			data << u8(0)
		}
	}
	data << payload
	$if macos {
		macho_grow_linkedit(mut data) or { build_fail('${exe}: ${err.msg()}') }
	}
	os.write_bytes(tmp, data) or { build_fail('cannot write ${tmp}: ${err.msg()}') }
	os.chmod(tmp, 0o755) or {}
	$if macos {
		mut slot := code.sign_slot_take()
		r := os.execute('codesign --force --sign - ${os.quoted_path(tmp)}')
		slot.release()
		if r.exit_code != 0 {
			build_fail('codesign: ${r.output.trim_space()}')
		}
	}
	os.mv(tmp, out) or { build_fail('cannot write ${out}: ${err.msg()}') }
	$if cx_arrow_lazy ? {
		build_ship_arrow_shim(out)
	}
	if native_only {
		build_native_only_check(prog, flags, out, train, work)
	}
}

// build_native_only_check is `cx build --native --native-only` (cx-private#2045):
// OUT runs once with the training run's arguments under CX_NATIVE_STRICT=top
// (top-level forms included: TOP-R3, once the ten Benchmarks Game programs read
// native under =top on a merged head, cx-private#2046),
// its output discarded and no standard input (the training run read the
// build's). A def or form that ran outside native code makes it exit 3
// naming the first, and the build is refused with status 3, OUT removed.
// A run that answers an error is graded against the walker's run of the
// program (CX_NATIVE=0, the same flags and arguments): the same exit status
// and, on its first error line, the same code and position.
fn build_native_only_check(prog string, flags []string, out string, train []string, work string) {
	serr := os.join_path(work, 'native-only.err')
	mut args := ''
	for t in train {
		args += ' ${os.quoted_path(t)}'
	}
	r := os.execute('env CX_NATIVE_STRICT=top ${os.quoted_path(os.real_path(out))}${args} > /dev/null 2> ${os.quoted_path(serr)} < /dev/null')
	msg := (os.read_file(serr) or { '' }).trim_space()
	if r.exit_code == 3 && msg.contains('cx-native: fell back at ') {
		os.rm(out) or {}
		eprintln('cx build: --native --native-only: ${prog} ran outside native code; no executable written')
		for l in msg.split_into_lines() {
			if l.starts_with('cx-native: fell back at ') || l.starts_with('cx-native: … and ') {
				eprintln(l)
			}
		}
		exit(3)
	}
	if r.exit_code == 0 {
		return
	}
	werr := os.join_path(work, 'walker.err')
	mut wcmd := 'env CX_NATIVE=0 ${os.quoted_path(os.executable())}'
	for f in flags {
		wcmd += ' ${os.quoted_path(f)}'
	}
	w := os.execute('${wcmd} ${os.quoted_path(prog)}${args} > /dev/null 2> ${os.quoted_path(werr)} < /dev/null')
	wmsg := (os.read_file(werr) or { '' }).trim_space()
	nc, np := build_err_code_pos(msg)
	wc, wp := build_err_code_pos(wmsg)
	if r.exit_code == w.exit_code && nc == wc && np == wp {
		return
	}
	os.rm(out) or {}
	build_fail('--native --native-only: the built executable of ${prog} exited ${r.exit_code} (${nc} at ${np}) where the walker exits ${w.exit_code} (${wc} at ${wp}): ${msg}')
}

// build_err_code_pos: the first error line's diagnostic code (cx-err:CXERnnnn)
// and its position (the first L:C on that line), '' when absent
fn build_err_code_pos(msg string) (string, string) {
	for l in msg.split_into_lines() {
		if !l.contains('cx-err:') && !l.starts_with('error') {
			continue
		}
		mut ecode := ''
		if i := l.index('cx-err:') {
			mut j := i + 7
			for j < l.len && (l[j].is_letter() || l[j].is_digit()) {
				j++
			}
			ecode = l[i + 7..j]
		}
		mut pos := ''
		for k := 0; k < l.len; k++ {
			if !l[k].is_digit() || (k > 0 && l[k - 1].is_digit()) {
				continue
			}
			mut e := k
			for e < l.len && l[e].is_digit() {
				e++
			}
			if e + 1 < l.len && l[e] == `:` && l[e + 1].is_digit() {
				mut f := e + 1
				for f < l.len && l[f].is_digit() {
					f++
				}
				pos = l[k..f]
				break
			}
		}
		return ecode, pos
	}
	return '', ''
}

// build_module_closure answers the program's path-form [?lib] closure: each
// module's text by its key (code.module_rel_key from the program's directory,
// an absolute resolver and what it reaches by its own path), followed
// through the modules' own top-level [?lib]s, as `cx PROG.cx` resolves them.
// A module that cannot be read refuses the build, naming it.
fn build_module_closure(prog string, src string) !map[string]string {
	root := os.dir(os.real_path(prog))
	mut out := map[string]string{}
	// a registered name the program's cx.lock maps to an https address
	// (lockfile.md §4.2), or an https [?lib] it pins (a row named by the
	// url), travels as its pinned bytes, under
	// code.payload_https_prefix + its url, with the libraries it reaches: OUT
	// loads it with no network and no cache (https://github.com/cx-home/cx-core-code/issues/347,
	// DESIGN-2130 rev 2); the lock's text travels with them (build_run)
	lock_https := if build_carry_off() {
		map[string]cx.ModuleLock{}
	} else {
		build_lock_https_rows(os.read_file(os.join_path(root, 'cx.lock')) or { '' })
	}
	// (the module's path, its text, anchored: reached through an absolute resolver)
	mut queue := [BundleItem{os.real_path(prog), src, false, false}]
	for queue.len > 0 {
		it := queue.pop()
		mut libs := build_lib_directives(it.text) or {
			return error('${it.path}: ${err.msg()}')
		}
		// a [?lib] of a bundled module inside a def body loads when the def
		// runs, so it travels too (cx-private#2049)
		libs << build_nested_bundled_libs(it.text)
		for lib in libs {
			if lib.resolver_kind in [.registered_name, .https_url]
				&& lib.resolver_source in lock_https {
				ml := lock_https[lib.resolver_source]
				key := code.payload_https_prefix + ml.resolved
				if key in out {
					continue
				}
				text := build_https_carry(ml) or {
					return error('${it.path}: [?lib \'${lib.resolver_source}\'] (cx.lock: ${ml.resolved}) cannot be carried: ${err.msg()}')
				}
				out[key] = text
				queue << BundleItem{ml.resolved, text, false, true}
				continue
			}
			if lib.resolver_kind == .registered_name {
				// a bundled module and the bundled modules it imports in turn
				// (cx-private#2008); a registered name with no bundled source is
				// one the runtime synthesizes (a codec's surface), not carried
				name := lib.resolver_source
				key := code.bundled_payload_key(name)
				if key in out {
					continue
				}
				text := code.bundled_stdlib_source(name) or { continue }
				out[key] = text
				queue << BundleItem{name, text, false, true}
				continue
			}
			if lib.resolver_kind != .file_path || it.bundled {
				continue
			}
			name := lib.resolver_source
			abs := os.is_abs_path(name)
			full := os.norm_path(if abs { name } else { os.join_path(os.dir(it.path), name) })
			anchored := abs || it.anchored
			key := if anchored { full } else { code.module_rel_key(full, root) }
			if key in out {
				continue
			}
			text := os.read_file(full) or {
				return error('${it.path}: [?lib \'${name}\'] cannot be carried: ${err.msg()}')
			}
			// cx-core-code#275: a def body `cx PROG.cx` refuses at load refuses
			// the build (OUT builds a carried module's defs at their first call)
			code.module_def_bodies_check(full, text) or {
				return error('${it.path}: ${err.msg()}')
			}
			out[key] = text
			queue << BundleItem{full, text, anchored, false}
		}
	}
	return out
}

// build_lib_directives answers a module's [?lib] forms as the loader reads
// them (code.module_loader_scan_directives, then cx.parse_lib): the closure is
// the loader's own, so a module OUT needs is never one the build missed. (The
// CLI's scan_lib_directives does not read a """…""" string, which bundled
// sources hold.)
fn build_lib_directives(src string) ![]cx.LibNode {
	mut out := []cx.LibNode{}
	for d in code.module_loader_scan_directives(src)! {
		if d.kind == .lib {
			out << cx.parse_lib(d.text)!
		}
	}
	return out
}

// build_nested_bundled_libs answers the [?lib] forms of `src` at any depth
// (code.module_lib_forms) that name a bundled module; a form the lib parser
// refuses is left out — the run refuses it where the def runs, not at load.
fn build_nested_bundled_libs(src string) []cx.LibNode {
	mut out := []cx.LibNode{}
	for text in code.module_lib_forms(src) {
		lib := cx.parse_lib(text) or { continue }
		if lib.resolver_kind == .registered_name {
			out << lib
		}
	}
	return out
}

// build_native_names answers each native the program and its own modules
// call (code.native_names_called), once, sorted; a bundled module's natives
// OUT reads from the text it carries.
fn build_native_names(src string, modules map[string]string) []string {
	mut seen := map[string]bool{}
	for n in code.native_names_called(src) {
		seen[n] = true
	}
	for key, text in modules {
		if !key.starts_with('bundled:') {
			for n in code.native_names_called(text) {
				seen[n] = true
			}
		}
	}
	mut out := seen.keys()
	out.sort()
	return out
}

struct BundleItem {
	path     string
	text     string
	anchored bool
	bundled  bool // a bundled module: its path-form [?lib]s resolve nowhere a build can follow
}

// embedded_run_grants splits the arguments a `cx build` executable is started with
// into the capability grants it takes at run time and the program's own arguments
// (DIVERGE-1, cx-private#1958): the leading `--allow-…` flags and the `--probe`
// preset are grants, a `--` after them (or first) ends them and is dropped, and the
// first other argument starts the program's argv.
fn embedded_run_grants(args []string) ([]string, []string) {
	mut grants := []string{}
	mut i := 0
	for i < args.len {
		a := args[i]
		if a == '--' {
			return grants, args[i + 1..].clone()
		}
		if a.starts_with('--allow-') || a == '--probe' {
			grants << a
			i++
			continue
		}
		break
	}
	return grants, args[i..].clone()
}

// c_string_escape writes s as the body of a C string literal.
fn c_string_escape(s string) string {
	mut b := strings.new_builder(s.len + 16)
	for ch in s {
		match ch {
			`\\` { b.write_string('\\\\') }
			`"` { b.write_string('\\"') }
			`\n` { b.write_string('\\n') }
			`\t` { b.write_string('\\t') }
			else {
				if ch < 32 || ch > 126 {
					b.write_string('\\${(ch >> 6) & 7}${(ch >> 3) & 7}${ch & 7}')
				} else {
					b.write_u8(ch)
				}
			}
		}
	}
	return b.str()
}

// build_align_cflag is the function alignment OUT's own objects are compiled
// with: the cli's (-falign-functions=64, CLI_LAYOUT_CFLAGS / the kit's
// CLI_KIT_LAYOUT_CFLAGS) when the kit carries cli.order, so the program's
// functions keep their loops on the cache-line offsets the compiler chose
// once the order file moves them behind the listed ones (the order alone
// moved wall time 3–7 % on the cli, cx-core-code#145; with the alignment it
// read even). Mach-O only, as the order is; CX_NATIVE_ORDER=0 drops both.
fn build_align_cflag() string {
	$if macos {
		kit := build_kit_dir()
		if os.exists(os.join_path(kit, 'cli.order')) && os.getenv('CX_NATIVE_ORDER') != '0' {
			return ' -falign-functions=64'
		}
	}
	return ''
}

// build_payload_bytes is the payload `cx build` appends to OUT: the program
// text, the run flags, the build record and the modules section, then the
// trailer naming their lengths (embedded_program_at reads it back).
fn build_payload_bytes(src string, flags_text string, record string, obytes []u8) []u8 {
	mut tail := []u8{len: cx_build_trailer}
	binary.little_endian_put_u32(mut tail[0..4], u32(flags_text.len))
	binary.little_endian_put_u32(mut tail[4..8], u32(record.len))
	binary.little_endian_put_u64(mut tail[8..16], u64(src.len))
	binary.little_endian_put_u64(mut tail[16..24], u64(obytes.len))
	for k, b in cx_build_magic.bytes() {
		tail[24 + k] = b
	}
	mut payload := []u8{cap: src.len + flags_text.len + record.len + obytes.len + cx_build_trailer}
	payload << src.bytes()
	payload << flags_text.bytes()
	payload << record.bytes()
	payload << obytes
	payload << tail
	return payload
}
