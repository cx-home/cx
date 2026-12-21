module code

import cx
import os

// io_addr_doc_io_notd_cx_no_pack_io.v — a cx data file read through io's
// address resolver (io.md "Addresses"; DESIGN-2125 §3.7, piece P6;
// https://github.com/cx-home/cx-private/issues/2125).
//
// Every entry point that reads a data DOCUMENT from a path accepts an address
// too, and reads it with the same parse -> carrier -> class mapping the io calls
// run. There are two ways in, by who holds the authority:
//
//   - a builtin a program calls (test:fixture-load, i18n:load-catalog,
//     mime:load-mime-types) reads through io_doc_read, which is io:read-file's
//     own dispatcher: a remote address charges `net` for its host, a `file://`
//     address charges `read` and the path roots, as io:read-file does;
//   - a CLI entry the caller typed (--data=, the convert input, cx table /
//     select, data's verbs through cli.read_input_path) reads through
//     io_addr_fetch_caller: the caller's authority, as the local --data read
//     has always been, with net held for exactly the typed host for the one
//     read and dropped after it; the §4.5 guard of the carrier's client still
//     runs (a hostname that resolves into a private range stays refused).
//
// A plain path never comes here: each entry point keeps its own local read.
// Loading CODE from an address (the program file, [?lib], imports) is out of
// scope (§3.7) and nothing here is reached by it.

// io_addr_fetch reads the whole file at address `spell`. It charges nothing;
// io_addr_fetch_caller and io_doc_read are its two callers' faces.
pub fn io_addr_fetch(spell string) ![]u8 {
	a, user := io_addr_parse(spell)!
	if a.scheme == 'file' {
		return os.read_bytes(a.path) or { return io_local_fail(a.path, err) }
	}
	io_addr_init()
	carrier := io_carrier_for(a.scheme) or {
		return IoFail{
			class:   'unsupported'
			cause:   'build'
			message: 'this build carries no ${a.scheme}'
		}
	}
	b0 := io_binding_for(spell) or { IoBinding{} }
	b := if user != '' && b0.user == '' {
		IoBinding{
			...b0
			user: user
		}
	} else {
		b0
	}
	return carrier.read(a, b, 0, -1)
}

// io_addr_fetch_caller reads address `spell` for a CLI entry: the caller
// typed it, so net is held for that host (and port) alone, for this read,
// whatever the capability set was; the set in force before is put back.
pub fn io_addr_fetch_caller(spell string) ![]u8 {
	a, _ := io_addr_parse(spell)!
	if a.scheme == 'file' {
		return io_addr_fetch(spell)
	}
	host := if a.host.contains(':') { '[${a.host}]' } else { a.host }
	spec := if a.port > 0 { '${host}:${a.port}' } else { host }
	saved_g := g_active_caps
	saved_tl := caps_snapshot()
	caps_set_list(['net']) or {}
	caps_set_net_hosts([spec])
	defer {
		g_active_caps = saved_g
		caps_restore(saved_tl)
	}
	return io_addr_fetch(spell)
}

// io_addr_fetch_caller_text is io_addr_fetch_caller's text: the octets must be
// UTF-8 (a cx data file is text), else class 'encoding' (CXER3400).
pub fn io_addr_fetch_caller_text(spell string) !string {
	data := io_addr_fetch_caller(spell)!
	if !utf8_validate(data) {
		return IoFail{
			class:   'encoding'
			cause:   ''
			message: 'invalid UTF-8'
		}
	}
	return data.bytestr()
}

// io_fail_line is one diagnostic line for a failed fetch: io's code and name
// first, then the op, the address and the carrier's message — the line a CLI
// entry prints before it exits.
pub fn io_fail_line(op string, where string, e IError) string {
	if e is IoFail {
		if e.class == 'auth' && e.cause == 'CXER6310' {
			return 'CXER6310 E_CONNECTOR_CREDENTIAL_INLINE: ${op}: ${e.message}'
		}
		ecode, nm := io_class_code(e.class)
		return '${ecode} ${nm}: ${op} ${where}: ${e.message}'
	}
	return 'CXER3414 E_IO_OS: ${op} ${where}: ${e.msg()}'
}

// IoDocErr — a document read through the dispatcher failed; `node` is the io
// error value io:read-file answered (its code is the situation's one code).
pub struct IoDocErr {
	Error
pub:
	node cx.Node
}

pub fn (e IoDocErr) msg() string {
	return err_code_of(e.node).all_after('cx-err:')
}

// io_doc_read reads the document at address `spell` for a builtin a program
// called: through io:read-file's dispatcher itself, so the charge (net for a
// remote host; read + roots for file://), the carrier and the code are those
// of io:read-file on the same address.
pub fn io_doc_read(spell string) !string {
	r := io_addr_route('io-read-file', [io_str(spell)]) or {
		return IoDocErr{
			node: mk_err('cx-err:CXER3412', 'E_IO_UNSUPPORTED: read-file ${spell}')
		}
	}
	if is_err_value(r) {
		return IoDocErr{
			node: r
		}
	}
	return io_arg_str(r) or {
		return IoDocErr{
			node: mk_err('cx-err:CXER3400', 'E_IO_ENCODING_INVALID: read-file ${spell}')
		}
	}
}

// io_doc_refusal answers the error a builtin hands back AS IS when its
// document read failed: a capability refusal (CXER0271) and a password inside
// the address (CXER6310) are the program's to see unchanged; any other failure
// is the builtin's own load error, with io's code named in its message.
pub fn io_doc_refusal(e IError) ?cx.Node {
	if e is IoDocErr {
		c := err_code_of(e.node)
		if c == cap_denied_code || c == 'cx-err:CXER6310' {
			return e.node
		}
	}
	return none
}
