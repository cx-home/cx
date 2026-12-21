module cxnet

// min_args.v — the floors of this pack's natives: the fewest arguments each
// one's arm reads (an args[i] not behind an args.len guard), declared to core
// with ring2_min_args_register at registration
// (https://github.com/cx-home/cx-platform-net/issues/35, on core's one check in
// dispatch_call_fallback, https://github.com/cx-home/cx-core-code/issues/415).
// A call with fewer arguments answers CXER0100 '<name>: expected at least <n>
// argument(s), got <m>' before the pack is asked, where it ended the process
// with a V panic (array.get: index out of range). A floor is never more than
// the fewest arguments a call in stdlib/*.cx passes;
// vcx/tests/net_min_args_sweep_test.v reads this file and holds both rules.
// A name whose arm checks its own count (net-line-iter, net-tls-accept,
// http-sse-publish, ...) has no row: its arm answers its own err.

// net_min_args — the net family (stdlib_net.v, stdlib_net_ip.v), declared by
// net_ring2_register
const net_min_args = {
	'net-accept':         1
	'net-accept-iter':    1
	'net-addr-to-string': 1
	'net-cidr-broadcast': 1
	'net-cidr-contains':  2
	'net-cidr-network':   1
	'net-cidr-parse':     1
	'net-cidr-prefix':    1
	'net-close':          1
	'net-dial':           1
	'net-dial-dtls':      1
	'net-dial-tcp':       1
	'net-dial-tls':       1
	'net-dial-udp':       1
	'net-dial-unix':      1
	'net-flush':          1
	'net-ip-is-loopback': 1
	'net-ip-is-private':  1
	'net-ip-parse':       1
	'net-is-eof':         1
	'net-is-open':        1
	'net-listen':         1
	'net-listen-dtls':    1
	'net-listen-tcp':     1
	'net-listen-tls':     1
	'net-listen-udp':     1
	'net-listen-unix':    1
	'net-local-addr':     1
	'net-parse-addr':     1
	'net-peer-cert':      1
	'net-read-all':       1
	'net-read-all-bytes': 1
	'net-read-bytes':     2
	'net-read-exact':     2
	'net-read-line':      1
	'net-recv':           2
	'net-recv-from':      2
	'net-remote-addr':    1
	'net-resolve':        1
	'net-send':           2
	'net-send-to':        3
	'net-set-deadline':   1
	'net-set-opt':        1
	'net-shutdown':       1
	'net-tls-info':       1
	'net-tls-wrap':       1
	'net-write-bytes':    2
	'net-write-line':     2
	'net-write-string':   2
}

// http_serve_min_args — the serve half of http (stdlib_http_serve.v), declared
// by http_serve_ring2_register; http-listen, http-respond and http-ws-accept
// carry core's floors (effect_point_min_arity)
const http_serve_min_args = {
	'http-heartbeat':     1
	'http-send-event':    2
	'http-sse':           1
	'http-stream-open':   1
}
