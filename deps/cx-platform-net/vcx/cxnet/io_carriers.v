@[has_globals]
module cxnet

import code { IoAddr, IoBinding, IoCond, IoEntry, ring2_builtin_register, ring2_pack_line }
import cx

// io_carriers.v — io's remote carriers link by need (cx-private#2125 P10X;
// https://github.com/cx-home/cx-private/issues/2125).
//
// An executable `cx build` makes holds only its program's closure
// (cx-private#2008). The carriers of io's remote addresses (http, https, ftp,
// ftps, sftp, s3) dial TLS and the http client, so an executable whose closure
// never reads a remote address must not hold them. Two things kept them in
// every executable, and this file answers both:
//
// 1. THE SEAM. core's IoCarrier is a V interface; V writes one method table
//    for it naming every type ever converted to it, and the table is live in
//    every executable (the CLI's address read reaches an IoCarrier call). So a
//    carrier type converted to IoCarrier was linked everywhere. The carriers
//    now cross the seam as IoFnCarrier, whose methods call the functions it
//    holds. V's table names every struct that has the interface's methods,
//    converted or not, so the four carrier structs spell theirs io_stat …
//    io_mkdir and implement nothing: the table names IoFnCarrier alone, and a
//    carrier's code is reached only from the new_<x>_io_carrier that fills
//    one in (net's tests and the s3 module take the same IoFnCarrier).
//
// 2. THE INSTALLER. io_carriers_install registers the four families' carriers
//    and is a pack line of its own ('io-carriers', exported as
//    cx_io_carriers_install) that claims the `io` family. cx build links the
//    line for a closure that names an io native, or resolves a module at run
//    time (the fill-everything case); every other executable links none and io
//    answers CXER3412 for a remote address there ("this build carries no …").
//    cx itself installs them: net's registration calls the installer, as the
//    composer runs every line in cx; an executable that links the net pack
//    carries them too (its net-dial-tls holds TLS already).

// IoFnCarrier — a carrier behind io's seam as eight functions
@[heap]
pub struct IoFnCarrier {
pub:
	stat_fn   fn (a IoAddr, b IoBinding) !IoEntry                         = unsafe { nil }
	read_fn   fn (a IoAddr, b IoBinding, offset i64, limit i64) ![]u8     = unsafe { nil }
	write_fn  fn (a IoAddr, b IoBinding, data []u8, cond IoCond) !IoEntry = unsafe { nil }
	append_fn fn (a IoAddr, b IoBinding, data []u8) !IoEntry              = unsafe { nil }
	remove_fn fn (a IoAddr, b IoBinding) !               = unsafe { nil }
	rename_fn fn (from IoAddr, to IoAddr, b IoBinding) ! = unsafe { nil }
	list_fn   fn (a IoAddr, b IoBinding) ![]IoEntry      = unsafe { nil }
	mkdir_fn  fn (a IoAddr, b IoBinding) !               = unsafe { nil }
}

pub fn (c &IoFnCarrier) stat(a IoAddr, b IoBinding) !IoEntry {
	return c.stat_fn(a, b)
}

pub fn (c &IoFnCarrier) read(a IoAddr, b IoBinding, offset i64, limit i64) ![]u8 {
	return c.read_fn(a, b, offset, limit)
}

pub fn (c &IoFnCarrier) write(a IoAddr, b IoBinding, data []u8, cond IoCond) !IoEntry {
	return c.write_fn(a, b, data, cond)
}

pub fn (c &IoFnCarrier) append(a IoAddr, b IoBinding, data []u8) !IoEntry {
	return c.append_fn(a, b, data)
}

pub fn (c &IoFnCarrier) remove(a IoAddr, b IoBinding) ! {
	c.remove_fn(a, b)!
}

pub fn (c &IoFnCarrier) rename(from IoAddr, to IoAddr, b IoBinding) ! {
	c.rename_fn(from, to, b)!
}

pub fn (c &IoFnCarrier) list(a IoAddr, b IoBinding) ![]IoEntry {
	return c.list_fn(a, b)
}

pub fn (c &IoFnCarrier) mkdir(a IoAddr, b IoBinding) ! {
	c.mkdir_fn(a, b)!
}

__global g_io_carriers_installed = false

// io_carriers_install — the one installer of io's remote carriers. Called by
// net's registration (net_ring2_register, so cx carries them) and by the fill
// of an executable whose closure names io; a second call does nothing.
@[export: 'cx_io_carriers_install']
pub fn io_carriers_install() {
	if g_io_carriers_installed {
		return
	}
	g_io_carriers_installed = true
	// the line cx build links for an io closure, and its claim on the io
	// family (a dispatcher that answers no name: io's natives are core's
	// io slot); the registrations after this belong to it
	ring2_pack_line('io-carriers', 'cx_io_carriers_install')
	ring2_builtin_register(io_carriers_claim, 'io')
	http_io_carrier_register()
	ftp_io_carrier_register()
	sftp_io_carrier_register()
	s3_io_carrier_register()
}

// io_carriers_claim answers no name: it is the io-carriers pack's claim on
// the io family, so a closure naming an io native links the pack's line
fn io_carriers_claim(name string, args []cx.Node) ?cx.Node {
	return none
}
