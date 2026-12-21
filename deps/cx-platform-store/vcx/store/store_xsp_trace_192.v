@[has_globals]
module store

import os
import time

// cx-platform-store#192 trace: with CX_STORE_TRACE_192=<dir> in the environment, a store client or
// daemon appends what it saw to <dir>/t192-<pid>.log (one line: the unix ms, the text). Nothing is
// read or written without the variable. The trace names which side was silent when a liveness
// window lapsed: a client that wrote nothing for over half the window says how long, who broke the
// silence (a request, a receive loop's beat, the heartbeat thread) and where its time went.
__global (
	sx_t192_state int // 0 = not read yet, 1 = off, 2 = on
	sx_t192_path  string
)

fn sx_t192_on() bool {
	if sx_t192_state == 0 {
		d := os.getenv('CX_STORE_TRACE_192')
		if d == '' {
			sx_t192_state = 1
		} else {
			sx_t192_path = os.join_path(d, 't192-${os.getpid()}.log')
			sx_t192_state = 2
		}
	}
	return sx_t192_state == 2
}

fn sx_t192(msg string) {
	if !sx_t192_on() {
		return
	}
	mut f := os.open_append(sx_t192_path) or { return }
	f.writeln('${time.utc().unix_milli()} ${msg}') or {}
	f.close()
}

// xcl_wrote — the session wrote a frame now (`who`: the request's op, a loop's beat, the heartbeat
// thread): a write that ends a silence of over half the window is traced
fn xcl_wrote(mut s XspClientSession, who string) {
	now := sx_now_ms()
	if s.liveness_ms > 0 && s.last_wrote > 0 && now - s.last_wrote > s.liveness_ms / 2 && sx_t192_on() {
		sx_t192('client ${s.host}:${s.port} wrote nothing for ${now - s.last_wrote} ms (window ${s.liveness_ms} ms), ended by ${who}; the last answer -${now - s.last_used} ms, the last beat -${now - s.last_beat} ms, the heartbeat thread ${if s.beating {
			'runs'
		} else {
			'does not run'
		}}, its last pass -${now - s.beat_pass} ms')
	}
	s.last_wrote = now
}
