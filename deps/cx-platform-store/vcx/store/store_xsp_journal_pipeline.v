@[has_globals]
module store

import code { cap_guard, crypto_random_octets, net_h_write }
import cx
import time

// https://github.com/cx-home/cx-platform-store/issues/175 lever (P) (JUDGED design-store151z 00:27 ET
// 12-12): a run's pages on a served run-lane journal, PIPELINED. journal.md §3.2: append-all's
// opts `pipeline: true` on a journal attached with lane "run" whose daemon confirmed
// store-journal-served sends the page and then collects the answer of the page before it — the
// daemon appends page k-1 while the client builds page k (the frame proxy read the two halves
// one after the other: daemon 3.35 ms + client 3.99 ms a page, issuecomment-7645380975). The
// call answers that earlier page's err, or () — never the page's own entries; an EMPTY batch
// with the opt sends nothing and collects every answer still on the wire (the caller's last
// call before it commits). The run's FIRST page goes alone and its own call answers it (its
// CXER4610 / CXER0136 stays the caller's to fall back on, for that page); its landing opens the
// pipeline, and the empty batch closes it. The daemon runs one connection's frames in arrival order, so the
// pages land in the order sent and each entry is byte-equal to the page sent alone. Any other
// exchange on the session collects the answers first. A connection lost with pages unanswered
// answers CXER1101 for them (the run refuses; never a resend of a page whose fate is unknown).
// Every other journal (no lane "run", an older daemon, file://) appends one page at a time.

fn jrn_pipe_wanted(opts cx.Node, has_opts bool) bool {
	return has_opts && (jrn_map_get(opts, 'pipeline') or { '' }) == 'true'
}

// jrn_opts_wire — the opts a served page carries: the caller's without `pipeline` (the client's
// own option), none when nothing is left — so a page with no other option is the request it was
// (byte-equal, and the daemon's no-parse reader takes it)
fn jrn_opts_wire(opts cx.Node, has_opts bool) ?cx.Node {
	if !has_opts {
		return none
	}
	if !opts.is_map_node() {
		return opts
	}
	mut keep := []cx.MapEntry{}
	for e in opts.map_entries() {
		if !e.key_image_is('pipeline') {
			keep << e
		}
	}
	if keep.len == 0 {
		return none
	}
	return cx.mk_map(keep)
}

// jrn_append_all_xsp_pipe — the pipelined page (or, with no events, the drain); none when the
// journal or the session does not take the pipeline (the caller then sends the page alone)
fn jrn_append_all_xsp_pipe(j &Journal, rb &RemoteBackend, feats string, events cx.Node, attribution cx.Node, opts cx.Node) ?cx.Node {
	if !j.run_lane || !feats.split(' ').contains(sxj_served_feature) {
		return none
	}
	sref := xcl_session(rb) or { return none }
	mut s := unsafe { &XspClientSession(sref) }
	// the run's first page goes alone and is answered by its own call (its CXER4610 / CXER0136
	// is the caller's to fall back on, for that page); its landing opens the pipeline
	s.mu.lock()
	open := s.pipe_open
	s.mu.unlock()
	if !open {
		return none
	}
	if d := cap_guard('net', 'store xsp journal-append-all') {
		return d
	}
	rid := (crypto_random_octets(16) or { return none }).hex()
	t0 := time.sys_mono_now()
	verb := sxj_append_all_verb_lane(j.tenant, rid, true, events, attribution, jrn_opts_wire(opts,
		true))
	t1 := time.sys_mono_now()
	g_xcl_aa_build_ns += t1 - t0
	if store_counting {
		xcl_exchanges++
	}
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	if s.pipe.len == 0 {
		if errn := xcl_ensure_locked(mut s) {
			return errn
		}
	}
	if !s.connected {
		return xcl_pipe_take_locked(mut s) or {
			xcl_unreachable('journal-append-all', 'connection closed mid-pipeline')
		}
	}
	s.next_stream++
	stream := s.next_stream
	b := sx_frame_text('request', stream, verb, false) or {
		return xcl_unreachable('journal-append-all', 'frame encode')
	}
	net_h_write(mut s.handle, b) or {
		// the page never left; the pages before it are lost with the connection
		msg := err.msg()
		xcl_teardown_locked(mut s)
		s.pipe_errs << xcl_unreachable('journal-append-all', 'write: ${msg}')
		return xcl_pipe_take_locked(mut s) or { xcl_unreachable('journal-append-all', msg) }
	}
	s.pipe << stream
	g_xcl_aa_pipelined++
	xcl_pipe_collect_locked(mut s, 1)
	g_xcl_aa_x_ns += time.sys_mono_now() - t1
	return xcl_pipe_take_locked(mut s) or { jrn_seq([]cx.Node{}) }
}

// xcl_pipe_take_locked — the oldest err answered for a pipelined page and not yet handed back
fn xcl_pipe_take_locked(mut s XspClientSession) ?cx.Node {
	if s.pipe_errs.len == 0 {
		return none
	}
	e := s.pipe_errs[0]
	s.pipe_errs.delete(0)
	return e
}

// xcl_pipe_lost_locked — the connection is gone: every page still unanswered answers CXER1101
fn xcl_pipe_lost_locked(mut s XspClientSession) {
	s.pipe_open = false
	for _ in s.pipe {
		s.pipe_errs << xcl_unreachable('journal-append-all', 'connection closed with a pipelined page unanswered')
	}
	s.pipe.clear()
}

// xcl_pipe_collect_locked reads the session's frames until at most `keep` pipelined pages are
// unanswered: each answer settles its page (an err is kept for the caller); a frame of any
// other stream is the advert / unrelated traffic it is to every exchange
fn xcl_pipe_collect_locked(mut s XspClientSession, keep int) {
	// cx-platform-store#192: the wait beats like every receive loop (xsp.md §5.1) — s.mu keeps
	// the heartbeat thread out while the answers are collected
	mut idle := i64(0)
	mut wrote := sx_now_ms()
	for s.pipe.len > keep {
		if !s.connected || idle >= i64(xcl_reply_ticks) * xsp_idle_tick_ms {
			xcl_teardown_locked(mut s)
			return
		}
		wrote = xcl_wait_beat_locked(mut s, wrote)
		w0 := sx_now_ms()
		match xcl_wait_frame_locked(mut s) {
			.idle {
				idle += xcl_idle_ms(w0)
				continue
			}
			.partial {
				continue
			}
			.whole {}
		}
		st, head, payload := xsp_read_frame_parts(mut s.handle, xcl_max_frame)
		match st {
			.idle {
				idle += xcl_idle_ms(w0)
				continue
			}
			.closed {
				xcl_teardown_locked(mut s)
				return
			}
			.frame {
				tcode := int(head[1])
				flags := head[10]
				if tcode < 1 || tcode >= xcl_frame_type_names.len || flags & 0xfc != 0 {
					xcl_teardown_locked(mut s)
					return
				}
				mut fstream := u64(0)
				for i in 2 .. 10 {
					fstream = (fstream << 8) | u64(head[i])
				}
				at := s.pipe.index(i64(fstream))
				if at < 0 || !(tcode == 3 || tcode == 7) {
					continue
				}
				s.pipe.delete(at)
				s.last_used = time.now().unix_milli()
				binary := flags & 0x01 != 0
				mut pv := cx.mk_null()
				if payload.len > 0 && binary {
					pv = cx.codec_parse_bytes_node('ast', payload) or {
						s.pipe_errs << xcl_unreachable('journal-append-all', 'broken framing')
						xcl_teardown_locked(mut s)
						return
					}
				} else if !binary {
					pv = code.bytes_string_node(payload.bytestr())
				}
				r := xcl_payload_value_node(pv, binary) or {
					s.pipe_errs << xcl_unreachable('journal-append-all', 'unreadable answer')
					continue
				}
				if tcode == 7 || xcl_is_err(r) {
					s.pipe_errs << if xcl_is_err(r) {
						r
					} else {
						xcl_unreachable('journal-append-all', 'error frame')
					}
				}
			}
		}
	}
}

// xcl_pipe_opened — a pipelined run's first page landed (answered alone): the session's next
// pages of that run go pipelined, on a run-lane journal whose daemon serves it
fn xcl_pipe_opened(rb &RemoteBackend, j &Journal, feats string) {
	if !j.run_lane || !feats.split(' ').contains(sxj_served_feature) {
		return
	}
	sref := xcl_session(rb) or { return }
	mut s := unsafe { &XspClientSession(sref) }
	s.mu.lock()
	s.pipe_open = true
	s.mu.unlock()
}

// xcl_pipe_drain — an empty batch (journal.md §3.2): every pipelined answer still on the wire
// collected, the pipeline closed; the oldest err not yet handed back, or an empty sequence
fn xcl_pipe_drain(rb &RemoteBackend) cx.Node {
	sref := xcl_session(rb) or { return jrn_seq([]cx.Node{}) }
	mut s := unsafe { &XspClientSession(sref) }
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	if s.pipe.len > 0 {
		xcl_pipe_collect_locked(mut s, 0)
	}
	s.pipe_open = false
	return xcl_pipe_take_locked(mut s) or { jrn_seq([]cx.Node{}) }
}
