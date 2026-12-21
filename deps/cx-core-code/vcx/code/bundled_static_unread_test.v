module code

// bundled_static_unread_test.v — https://github.com/cx-home/cx-examples/issues/249: a product's embedded source
// registers WITHOUT one of its bytes being read. register_bundled_embed's blank check read every source up to its
// first byte that is no whitespace, so each process paged in the first 16 KB page of every product source at
// start-up — 28 pages, 0.46 MB of the resident set of `cx --version` and of an interpreted mandelbrot 16000 alike
// (box-2 arm64). The source here lies on a page with no access: a read of it ends the test by a signal.

#include <sys/mman.h>

fn C.mmap(addr voidptr, len usize, prot int, flags int, fd int, off i64) voidptr
fn C.mprotect(addr voidptr, len usize, prot int) int
fn C.munmap(addr voidptr, len usize) int

const bsu_page = usize(16384)

fn bsu_page_of(text string) &u8 {
	p := C.mmap(unsafe { nil }, bsu_page, C.PROT_READ | C.PROT_WRITE, C.MAP_PRIVATE | C.MAP_ANON, -1, 0)
	assert p != voidptr(-1), 'mmap failed'
	unsafe { vmemcpy(p, text.str, text.len) }
	return unsafe { &u8(p) }
}

fn test_a_static_source_registers_unread() {
	text := '[?def greet scope=public pure [returns string] (\$n::string) [\$concat "hi " \$n]]'
	p := bsu_page_of(text)
	assert C.mprotect(p, bsu_page, C.PROT_NONE) == 0
	// registered while no byte of it can be read
	register_bundled_static('cx-stdlib/bsu-unread', unsafe { tos(p, text.len) }) or {
		assert false, 'registration refused: ${err}'
		return
	}
	assert 'cx-stdlib/bsu-unread' in product_registered_sources()
	assert 'cx-stdlib/bsu-unread' in bundled_stdlib_names()
	// readable again: the lookup answers the same bytes, not a copy
	assert C.mprotect(p, bsu_page, C.PROT_READ) == 0
	src := bundled_stdlib_source('cx-stdlib/bsu-unread') or {
		assert false, 'the registered source did not answer'
		return
	}
	assert src == text
	assert src.str == p
}

fn test_a_static_source_refuses_by_name_and_by_length() {
	p := bsu_page_of('x')
	assert C.mprotect(p, bsu_page, C.PROT_NONE) == 0
	register_bundled_static('bsu', unsafe { tos(p, 1) }) or { assert err.msg().contains('no bundled resolver name'), err.msg() }
	assert 'bsu' !in product_registered_sources()
	register_bundled_static('cx-stdlib/bsu-empty', unsafe { tos(p, 0) }) or { assert err.msg().contains('empty source'), err.msg() }
	assert 'cx-stdlib/bsu-empty' !in product_registered_sources()
	register_bundled_static('cx-stdlib/bsu-twice', unsafe { tos(p, 1) })!
	register_bundled_static('cx-stdlib/bsu-twice', unsafe { tos(p, 1) }) or { assert err.msg().contains('already registered'), err.msg() }
	assert product_registered_sources().filter(it == 'cx-stdlib/bsu-twice').len == 1
}

fn test_every_registered_source_goes_to_the_module_table_unread() {
	// register_bundled_stdlib hands every source to a program's module table at its start: no byte read there either
	text := '[?def one scope=public pure [returns int] () 1]'
	p := bsu_page_of(text)
	assert C.mprotect(p, bsu_page, C.PROT_NONE) == 0
	register_bundled_static('cx-stdlib/bsu-table', unsafe { tos(p, text.len) })!
	src := bundled_stdlib_source('cx-stdlib/bsu-table') or {
		assert false, 'the registered source did not answer'
		return
	}
	assert src.str == p && src.len == text.len
	assert C.mprotect(p, bsu_page, C.PROT_READ) == 0
}

fn test_a_run_time_string_of_whitespace_alone_still_refuses_at_once() {
	register_bundled_source('cx-stdlib/bsu-blank2', '  \n') or { assert err.msg().contains('empty source'), err.msg() }
	assert 'cx-stdlib/bsu-blank2' !in product_registered_sources()
}
