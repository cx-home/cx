module cxstore

// held_write_iov (Windows) — no writev: a write a span, as held_write_parts
// always did; a flush cuts only the bodies of pack_active_cut_min and up here.

const held_iov_cut_min = pack_active_cut_min

fn held_write_iov(fd int, buf []u8, cuts []AppendCut) ! {
	mut at := 0
	for c in cuts {
		held_write_all(fd, buf[at..c.at])!
		held_write_all(fd, c.body)!
		at = c.at
	}
	held_write_all(fd, buf[at..])!
}

// held_write_iov_at — no log is written by place here (set_zero_ahead is off)
fn held_write_iov_at(fd int, off i64, buf []u8, cuts []AppendCut) ! {
	return error('no positioned write on this platform')
}
