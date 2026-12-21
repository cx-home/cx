module fabric

import code { NetHandle, xsp_frame_octets }
import net
import store
import time

// cx-platform-fabric#11 (the rate rows, box-p p8: ~2 us of the publisher's
// reader a 1 KB frame in store.xsp_read_frame — three exact reads a frame,
// each a buffer and a move of everything buffered behind it, a 4 KiB socket
// read every four frames): a fabric connection's reader takes its frames in
// place from the handle's buffer (fs_read_frame, FsConn.rd_at) — one copy a
// frame, 64 KiB socket reads once frames flow. It answers what
// store.xsp_read_frame answers for the same octets, however they arrive.

struct RfSide {
mut:
	client &net.TcpConn
	c      &FsConn
}

fn rf_side(deadline_ms int) RfSide {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	addr := l.addr() or { panic(err) }
	mut client := net.dial_tcp(addr.str()) or { panic(err) }
	mut side := l.accept() or { panic(err) }
	return RfSide{
		client: client
		c:      &FsConn{
			id:     1
			open:   true
			handle: &NetHandle{
				kind:             'socket'
				transport:        'tcp'
				is_open:          true
				conn:             side
				read_deadline_ms: deadline_ms
			}
		}
	}
}

fn rf_frames() [][]u8 {
	mut fs := [][]u8{}
	fs << xsp_frame_octets(5, 1, '', false, false, []u8{}) or { panic(err) }
	fs << xsp_frame_octets(1, 2, '', false, false, '[read channel="c"]'.bytes()) or { panic(err) }
	fs << xsp_frame_octets(1, 3, 'did:key:z6Mkprincipal', false, false, 'x'.repeat(1000).bytes()) or {
		panic(err)
	}
	for i in 0 .. 40 {
		fs << xsp_frame_octets(1, u64(100 + i), '', false, false, '[emit channel="bench/s" [value [m i="${i}" p="${'x'.repeat(1024)}"]]]'.bytes()) or {
			panic(err)
		}
	}
	fs << xsp_frame_octets(1, 4, '', false, true, []u8{len: 5000, init: u8(index)}) or { panic(err) }
	fs << xsp_frame_octets(1, 5, '', false, false, 'y'.repeat(150000).bytes()) or { panic(err) }
	for i in 0 .. 300 {
		fs << xsp_frame_octets(1, u64(1000 + i), '', false, false, '[emit channel="bench/s" [value [m i="${i}"]]]'.bytes()) or {
			panic(err)
		}
	}
	fs << xsp_frame_octets(8, 6, '', true, false, '1'.bytes()) or { panic(err) }
	return fs
}

// rf_send writes `all` in pieces of the sizes `cuts` names in turn (a pause after the small ones)
fn rf_send(mut c net.TcpConn, all []u8, cuts []int) {
	mut at := 0
	mut k := 0
	for at < all.len {
		n := if at + cuts[k % cuts.len] > all.len { all.len - at } else { cuts[k % cuts.len] }
		c.write(all[at..at + n]) or { panic(err) }
		if n < 64 {
			time.sleep(200 * time.microsecond)
		}
		at += n
		k++
	}
}

fn test_a_reader_reads_the_frames_the_store_reader_reads_however_the_octets_arrive() {
	frames := rf_frames()
	mut all := []u8{}
	for f in frames {
		all << f
	}
	for cuts in [[1 << 30], [1, 2, 3, 5, 8, 13, 400], [17], [4096], [4095, 1, 4097], [65536],
		[100000, 7], [1100, 13]] {
		mut a := rf_side(2000)
		mut b := rf_side(2000)
		ta := spawn rf_send(mut a.client, all, cuts)
		tb := spawn rf_send(mut b.client, all, cuts)
		for i, f in frames {
			st, got := fs_read_frame(mut a.c, 16777216)
			assert st == .frame, 'cuts ${cuts} frame ${i}: ${st}'
			assert got == f, 'cuts ${cuts} frame ${i}'
			st2, want := store.xsp_read_frame(mut b.c.handle, 16777216)
			assert st2 == .frame && want == f
		}
		ta.wait()
		tb.wait()
		assert a.c.rd_at == 0 && a.c.handle.rbuf.len == 0, 'octets left behind the last frame'
		// the peer closes: closed, as the store reader
		a.client.close() or {}
		b.client.close() or {}
		st, _ := fs_read_frame(mut a.c, 16777216)
		st2, _ := store.xsp_read_frame(mut b.c.handle, 16777216)
		assert st == .closed && st2 == .closed
	}
}

fn test_a_reader_knows_a_buffered_frame_behind_the_one_it_read() {
	mut a := rf_side(2000)
	f := xsp_frame_octets(1, 2, '', false, false, '[read channel="c"]'.bytes()) or { panic(err) }
	mut two := f.clone()
	two << f
	two << f[..f.len - 1]
	a.client.write(two) or { panic(err) }
	time.sleep(50 * time.millisecond)
	st, got := fs_read_frame(mut a.c, 1024)
	assert st == .frame && got == f
	assert fs_frame_buffered_at(a.c.handle, a.c.rd_at), 'the second frame is buffered'
	st2, got2 := fs_read_frame(mut a.c, 1024)
	assert st2 == .frame && got2 == f
	assert !fs_frame_buffered_at(a.c.handle, a.c.rd_at), 'a frame one octet short read as whole'
	a.client.write(f[f.len - 1..]) or { panic(err) }
	st3, got3 := fs_read_frame(mut a.c, 1024)
	assert st3 == .frame && got3 == f
}

fn test_a_reader_answers_idle_closed_and_refusals_as_the_store_reader() {
	f := xsp_frame_octets(1, 2, '', false, false, '[read channel="c"]'.bytes()) or { panic(err) }
	// nothing arrives within a deadline tick: idle, both
	mut a := rf_side(20)
	mut b := rf_side(20)
	st, _ := fs_read_frame(mut a.c, 1024)
	st2, _ := store.xsp_read_frame(mut b.c.handle, 1024)
	assert st == .idle && st2 == .idle
	assert a.c.rd_tmp.len == 0, 'an idle connection kept its read buffer'
	// part of a frame, then nothing: closed after the laps, both
	a.client.write(f[..20]) or { panic(err) }
	b.client.write(f[..20]) or { panic(err) }
	st3, _ := fs_read_frame(mut a.c, 1024)
	st4, _ := store.xsp_read_frame(mut b.c.handle, 1024)
	assert st3 == .closed && st4 == .closed
	// an unknown version, and a payload above the bound: closed, both
	mut bad := f.clone()
	bad[0] = 9
	for octets in [bad, xsp_frame_octets(1, 2, '', false, false, 'z'.repeat(2000).bytes()) or { panic(err) }] {
		mut x := rf_side(2000)
		mut y := rf_side(2000)
		x.client.write(octets) or { panic(err) }
		y.client.write(octets) or { panic(err) }
		sx, _ := fs_read_frame(mut x.c, 1024)
		sy, _ := store.xsp_read_frame(mut y.c.handle, 1024)
		assert sx == .closed && sy == .closed
	}
}
