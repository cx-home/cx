module code

import cx

// io_addr_doc_io_d_cx_no_pack_io.v — the `-d cx_no_pack_io` twins of
// io_addr_doc_io_notd_cx_no_pack_io.v: with io compiled out no address is
// carried, so a data document named by an address answers CXER3412 ("this
// build carries no <scheme>") at every entry point; a plain path is untouched.

pub fn io_addr_fetch(spell string) ![]u8 {
	a, _ := io_addr_parse(spell)!
	return IoFail{
		class:   'unsupported'
		cause:   'build'
		message: 'this build carries no ${a.scheme}'
	}
}

pub fn io_addr_fetch_caller(spell string) ![]u8 {
	return io_addr_fetch(spell)
}

pub fn io_addr_fetch_caller_text(spell string) !string {
	return io_addr_fetch(spell)!.bytestr()
}

pub fn io_fail_line(op string, where string, e IError) string {
	if e is IoFail {
		ecode, nm := io_class_code(e.class)
		return '${ecode} ${nm}: ${op} ${where}: ${e.message}'
	}
	return 'CXER3414 E_IO_OS: ${op} ${where}: ${e.msg()}'
}

pub struct IoDocErr {
	Error
pub:
	node cx.Node
}

pub fn (e IoDocErr) msg() string {
	return err_code_of(e.node).all_after('cx-err:')
}

pub fn io_doc_read(spell string) !string {
	a, _ := io_addr_parse(spell) or {
		return IoDocErr{
			node: io_fail_err('read-file', spell, err)
		}
	}
	return IoDocErr{
		node: mk_err('cx-err:CXER3412',
			'E_IO_UNSUPPORTED: read-file ${spell}: this build carries no ${a.scheme}')
	}
}

pub fn io_doc_refusal(e IError) ?cx.Node {
	if e is IoDocErr {
		c := err_code_of(e.node)
		if c == cap_denied_code || c == 'cx-err:CXER6310' {
			return e.node
		}
	}
	return none
}
