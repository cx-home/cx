@[has_globals]
module cli

import os

// input_path.v — the one read of a data verb's FILE argument (DESIGN-2125
// §3.7, piece P6; https://github.com/cx-home/cx-private/issues/2125).
//
// A FILE spelled as an address (one of the closed scheme set of io.md
// "Addresses": file:// http:// https:// ftp:// ftps:// sftp:// s3://) is read
// by the resolver a binary that carries io's carriers installs at start
// (set_address_reader: the full `cx` installs core's io_addr_fetch_caller_text).
// This module is Ring 0 and names no carrier; a binary that installs none
// (the data-profile `cx`) answers one line for an address: this build carries
// no <scheme>. A plain path reads exactly as before.

// AddressReader reads the whole data document at an address, or fails with
// a one-line message that names io's code.
pub type AddressReader = fn (addr string) !string

__global g_cli_address_reader = AddressReader(unsafe { nil })

// set_address_reader installs the address resolver (once, at start).
pub fn set_address_reader(r AddressReader) {
	g_cli_address_reader = r
}

// address_schemes — io.md's closed scheme set (core's io_addr_schemes).
const address_schemes = ['file', 'http', 'https', 'ftp', 'ftps', 'sftp', 's3']

// is_address reports whether a FILE argument is spelled as an address.
pub fn is_address(s string) bool {
	i := s.index('://') or { return false }
	if i < 1 || i > 5 {
		return false
	}
	return s[..i] in address_schemes
}

// read_input_path reads a data verb's FILE argument: a local path with
// os.read_file, an address through the installed resolver.
pub fn read_input_path(path string) !string {
	if !is_address(path) {
		return os.read_file(path)
	}
	if isnil(g_cli_address_reader) {
		return error('CXER3412 E_IO_UNSUPPORTED: read ${path}: this build carries no ${path.all_before('://')}')
	}
	return g_cli_address_reader(path)!
}
