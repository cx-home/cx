module fabric

import net
import os
import time

// fab_remote_reply_spin_ns — how long a request turn's reply read looks at
// the socket without parking before it parks in its read
// (cx-platform-fabric#32). A served $fabric:publish from a held link was
// ~56 us on box-p (1 KB, ack on-process), the client's own code ~5 us and the
// daemon's CPU ~11 us of it: the rest was the client parked in select and
// its wake-up when the ack landed (60 % of the client thread's samples over
// 30,000 publishes). The daemon's reader looks at its socket the same way
// for a paced flow (fs_read_spin, #11). It costs a core's time only while a
// turn awaits its reply, at most this long a read; a reply later than it
// is read by the parked read as before.
const fab_remote_reply_spin_ns = i64(100_000)

// fab_remote_reply_spin_max_ns — the bound any setting is held under
const fab_remote_reply_spin_max_ns = i64(1_000_000)

// fab_remote_reply_spin — the reply spin a handle opened now takes:
// CX_FABRIC_REPLY_SPIN_NS when set (-1 or 0 = off), else the default
fn fab_remote_reply_spin() i64 {
	return fab_remote_reply_spin_of(os.getenv('CX_FABRIC_REPLY_SPIN_NS'))
}

// fab_remote_reply_spin_of — the spin a CX_FABRIC_REPLY_SPIN_NS value names:
// '' or a value that is not a number = the default, below 1 = off, above
// the bound = the bound
fn fab_remote_reply_spin_of(v string) i64 {
	t := v.trim_space()
	if t == '' {
		return fab_remote_reply_spin_ns
	}
	body := if t.starts_with('-') { t[1..] } else { t }
	if body == '' || !body.bytes().all(it >= `0` && it <= `9`) {
		return fab_remote_reply_spin_ns
	}
	n := t.i64()
	if n < 1 {
		return 0
	}
	return if n > fab_remote_reply_spin_max_ns { fab_remote_reply_spin_max_ns } else { n }
}

// fab_remote_read_spin looks at the handle's plain TCP socket without
// parking for up to `spin_ns`: the octets it read into fr.rblock, or 0 —
// nothing came, the peer closed, a fault, a TLS or unix connection (the
// parked read that follows meets each as before). The caller holds the read
// side.
fn fab_remote_read_spin(mut fr FabricRemote, spin_ns i64) int {
	h := fr.net
	if isnil(h) || !isnil(h.ssl) || isnil(h.conn) || fr.rblock.len == 0 {
		return 0
	}
	fd := h.conn.sock.handle
	fr.rd_spins++
	t0 := time.sys_mono_now()
	for {
		r := C.recv(i32(fd), fr.rblock.data, usize(fr.rblock.len), i32(net.msg_dontwait))
		if r > 0 {
			fr.rd_spin_hits++
			return int(r)
		}
		if r == 0 {
			return 0
		}
		e := C.errno
		if e != C.EAGAIN && e != C.EWOULDBLOCK && e != C.EINTR {
			return 0
		}
		if time.sys_mono_now() - t0 >= spin_ns {
			return 0
		}
	}
	return 0
}
