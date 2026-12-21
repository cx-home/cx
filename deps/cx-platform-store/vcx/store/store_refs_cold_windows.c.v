module store

import os

// The Windows twin of store_refs_cold_nix.c.v (cx-platform-store#19): a
// checkpoint image is a read-only view of the file (CreateFileMapping +
// MapViewOfFile), its pages the page cache's as on the unix side. A failed map
// falls back to reading the file, as there. The platform profile did not check
// for windows before: cold_map/cold_unmap existed only in the _nix file.

fn C.CreateFileW(&u16, u32, u32, voidptr, u32, u32, voidptr) voidptr
fn C.CreateFileMappingW(voidptr, voidptr, u32, u32, u32, &u16) voidptr
fn C.MapViewOfFile(voidptr, u32, u32, u32, usize) voidptr
fn C.UnmapViewOfFile(voidptr) bool
fn C.CloseHandle(voidptr) bool
fn C.VirtualAlloc(voidptr, usize, u32, u32) voidptr
fn C.VirtualFree(voidptr, usize, u32) bool

const cold_generic_read = u32(0x80000000)
const cold_file_share_read = u32(0x00000001)
const cold_file_share_delete = u32(0x00000004)
const cold_open_existing = u32(3)
const cold_file_attribute_normal = u32(0x80)
const cold_page_readonly = u32(0x02)
const cold_file_map_read = u32(0x0004)

fn cold_read_fallback(path string) !([]u8, voidptr, usize) {
	data := os.read_bytes(path) or {
		return error('checkpoint image ${os.base(path)} unreadable: ${err.msg()}')
	}
	return data, unsafe { nil }, usize(0)
}

fn cold_map(path string, size int) !([]u8, voidptr, usize) {
	if size <= 0 {
		return cold_read_fallback(path)
	}
	h := C.CreateFileW(path.to_wide(), cold_generic_read, cold_file_share_read | cold_file_share_delete,
		unsafe { nil }, cold_open_existing, cold_file_attribute_normal, unsafe { nil })
	if isnil(h) || h == voidptr(-1) {
		return cold_read_fallback(path)
	}
	m := C.CreateFileMappingW(h, unsafe { nil }, cold_page_readonly, 0, 0, unsafe { nil })
	if isnil(m) {
		C.CloseHandle(h)
		return cold_read_fallback(path)
	}
	ptr := C.MapViewOfFile(m, cold_file_map_read, 0, 0, usize(size))
	// the view holds the mapping and the file open: both handles can go now
	C.CloseHandle(m)
	C.CloseHandle(h)
	if isnil(ptr) {
		return cold_read_fallback(path)
	}
	mut data := []u8{}
	unsafe {
		data.data = ptr
		data.len = size
		data.cap = size
		data.flags = .nofree
	}
	return data, ptr, usize(size)
}

fn cold_unmap(ptr voidptr, len usize) {
	_ = len
	if !isnil(ptr) {
		C.UnmapViewOfFile(ptr)
	}
}

// cold_remap — store_refs_cold_nix.c.v's renewal of a mapping in place. A
// view cannot be replaced at its address atomically here, so a level keeps its
// view for its life, as before (cx-platform-store#26).
fn cold_remap(ptr voidptr, len usize, path string) bool {
	_ = ptr
	_ = len
	_ = path
	return false
}

// A view is kept for the image's life here, so an image holds no descriptor
// for renewals (store_refs_cold_nix.c.v); the bound stays at its floor.
fn cold_fd_soft_limit() i64 {
	return 256
}

fn cold_fd_open(path string) int {
	_ = path
	return -1
}

fn cold_fd_close(fd int) {
	_ = fd
}

fn cold_fd_size(fd int) i64 {
	_ = fd
	return -1
}

fn cold_remap_fd(ptr voidptr, len usize, fd int) bool {
	_ = ptr
	_ = len
	_ = fd
	return false
}

// sfilt_mem_alloc — store_refs_cold_nix.c.v's pages of their own for a stack
// filter's words: committed zeroed pages (VirtualAlloc), released whole by
// sfilt_mem_free.
fn sfilt_mem_alloc(n usize) voidptr {
	return C.VirtualAlloc(unsafe { nil }, n, u32(0x1000 | 0x2000), u32(0x04)) // MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE
}

fn sfilt_mem_free(p voidptr, n usize) {
	_ = n
	C.VirtualFree(p, 0, u32(0x8000)) // MEM_RELEASE
}

// cold_pread — the cold block cache is not used on Windows (images map).
fn cold_pread(fd int, buf voidptr, n int, off i64) int {
	return -1
}
