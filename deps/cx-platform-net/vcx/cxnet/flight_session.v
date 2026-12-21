@[has_globals]
module cxnet

import cx
import code {
	mk_err,
	net_close_id,
	net_handle_id,
}
import sync

// flight_session.v — Flight SQL SESSIONS, for what one call cannot hold: a
// TRANSACTION (cx-private#1096 piece three; RULED: 1096-5). The one-shot verbs
// dial, authenticate and close per call; a transaction spans calls, so it
// needs a connection and a credential that outlive them — the `$sql-open`
// shape (db_access.md §2): a handle in a process registry, the authority taken
// ONCE at connect.
//
//   [$flight-sql-connect URL OPTS?]  -> [flight-sql handle=N url=URL]
//   [$flight-sql-query H …] [$flight-sql-exec H …] [$flight-sql-catalog H …]
//                                    — H in place of the URL: the session's
//                                      connection, credential and transaction
//   [$flight-sql-begin H]            -> H (BeginTransaction; every statement on
//                                      H carries its transaction_id after)
//   [$flight-sql-commit H] / [$flight-sql-rollback H]
//                                    -> null (EndTransaction COMMIT / ROLLBACK)
//   [$flight-sql-close H]            -> null (an open transaction rolls back)
//
// `connect` charges `net` on the URL like every dial; the session verbs take
// no capability of their own (db_access.md §5: the authority was taken at
// open), and an unknown or closed handle is CXER1120.

@[heap]
struct FlightSession {
mut:
	d   FlightDial
	url string
	txn []u8
}

@[heap]
struct FlightRegistry {
mut:
	mu       &sync.Mutex = sync.new_mutex()
	sessions map[int]&FlightSession
	next_id  int = 1
}

__global (
	g_flight_reg voidptr
)

// The registry is made on first use, and two [par k] workers can make that
// first use at once: unlocked, each could make a registry, one of the two
// pointers would win, and a session registered in the other would answer
// "unknown flight-sql session" (the shape of cx-platform-db#10). The nil check
// and the make are under a lock that exists before any worker does.
const g_flight_reg_init = sync.new_mutex()

fn flight_reg() &FlightRegistry {
	g_flight_reg_init.lock()
	if g_flight_reg == unsafe { nil } {
		g_flight_reg = voidptr(&FlightRegistry{})
	}
	g_flight_reg_init.unlock()
	return unsafe { &FlightRegistry(g_flight_reg) }
}

fn flight_session_get(id int) ?&FlightSession {
	mut reg := flight_reg()
	reg.mu.lock()
	defer {
		reg.mu.unlock()
	}
	return reg.sessions[id] or { return none }
}

// flight_handle_of reads a [flight-sql handle=N] element's id.
fn flight_handle_of(n cx.Node) ?int {
	if n.is_element() && n.element().name == 'flight-sql' {
		for a in n.element().attrs {
			if a.name == 'handle' {
				return cx.scalar_value_str_public(a.value).int()
			}
		}
	}
	return none
}

fn flight_handle_node(id int, url string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'flight-sql'
		attrs: [
			cx.Attribute{
				name:  'handle'
				value: cx.sv_of(i64(id))
			},
			cx.Attribute{
				name:  'url'
				value: cx.sv_of(url)
			},
		]
	})
}

fn flight_sql_connect(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER0108', 'E_ARG: flight-sql-connect expects (\$url, \$opts?)')
	}
	// flight_open's operand checks, capability, dial and Handshake, with no
	// second operand to read: the URL stands in for it
	mut pass := [args[0], args[0]]
	if args.len > 1 {
		pass << args[1]
	}
	if flight_handle_of(args[0]) != none {
		return mk_err('cx-err:CXER0100',
			'E_OPERAND_KIND: flight-sql-connect takes a URL, not a session')
	}
	d, url, _, _ := flight_open('flight-sql-connect', pass, 'url')
	if !d.ok {
		return d.err
	}
	mut reg := flight_reg()
	reg.mu.lock()
	id := reg.next_id
	reg.next_id++
	reg.sessions[id] = &FlightSession{
		d:   d
		url: url
	}
	reg.mu.unlock()
	return flight_handle_node(id, url)
}

fn flight_session_arg(verb string, args []cx.Node) (int, &FlightSession, cx.Node) {
	if args.len < 1 {
		return 0, unsafe { nil }, mk_err('cx-err:CXER0108', 'E_ARG: ${verb} expects (\$session)')
	}
	id := flight_handle_of(args[0]) or {
		return 0, unsafe { nil }, mk_err('cx-err:CXER0100',
			'E_OPERAND_KIND: ${verb} expects a [flight-sql] session from flight-sql-connect')
	}
	sess := flight_session_get(id) or {
		return id, unsafe { nil }, flight_err('unknown flight-sql session ${id} — closed, or never connected')
	}
	return id, sess, cx.mk_null()
}

// flight_sql_begin opens a transaction on the session: BeginTransaction
// (ActionBeginTransactionRequest {}) answers Result(Any(
// ActionBeginTransactionResult { bytes transaction_id = 1 })).
fn flight_sql_begin(args []cx.Node) cx.Node {
	_, mut sess, e := flight_session_arg('flight-sql-begin', args)
	if isnil(sess) {
		return e
	}
	if sess.txn.len > 0 {
		return flight_err('flight-sql-begin: the session already has an open transaction — commit or roll it back first')
	}
	bodies, r := flight_action(mut sess.d.c, 'BeginTransaction', flight_any(
		flight_sql_type_prefix + 'ActionBeginTransactionRequest', []u8{})) or {
		return flight_unreachable('flight-sql-begin', sess.url, err.msg())
	}
	if r.grpc_status != 0 {
		return flight_status_err('BeginTransaction', r)
	}
	for b in bodies {
		v := flight_any_value(b) or { return flight_err('BeginTransaction: ${err.msg()}') }
		for f in flpb_fields(v) or { return flight_err('BeginTransaction: ${err.msg()}') } {
			if f.num == 1 && f.wire == 2 && f.data.len > 0 {
				sess.txn = f.data.clone()
			}
		}
	}
	if sess.txn.len == 0 {
		return flight_err('BeginTransaction answered no transaction id')
	}
	return args[0]
}

// flight_end_txn sends EndTransaction (ActionEndTransactionRequest {
// transaction_id = 1; action = 2: COMMIT 1, ROLLBACK 2 }).
fn flight_end_txn(mut sess FlightSession, action int) !FlightCall {
	mut m := []u8{}
	flpb_len(mut m, 1, sess.txn)
	flpb_uint(mut m, 2, u64(action))
	_, r := flight_action(mut sess.d.c, 'EndTransaction', flight_any(flight_sql_type_prefix +
		'ActionEndTransactionRequest', m))!
	return r
}

fn flight_sql_end(args []cx.Node, action int) cx.Node {
	verb := if action == 1 { 'flight-sql-commit' } else { 'flight-sql-rollback' }
	_, mut sess, e := flight_session_arg(verb, args)
	if isnil(sess) {
		return e
	}
	if sess.txn.len == 0 {
		return flight_err('${verb}: the session has no open transaction')
	}
	r := flight_end_txn(mut sess, action) or {
		return flight_unreachable(verb, sess.url, err.msg())
	}
	if r.grpc_status != 0 {
		return flight_status_err('EndTransaction', r)
	}
	sess.txn = []u8{}
	return cx.mk_null()
}

// flight_sql_close closes the session's connection; a transaction still open
// is rolled back first, so closing never commits by accident.
fn flight_sql_close(args []cx.Node) cx.Node {
	id, mut sess, e := flight_session_arg('flight-sql-close', args)
	if isnil(sess) {
		return e
	}
	if sess.txn.len > 0 {
		flight_end_txn(mut sess, 2) or {}
	}
	mut reg := flight_reg()
	reg.mu.lock()
	reg.sessions.delete(id)
	reg.mu.unlock()
	if id_ := net_handle_id(sess.d.conn) {
		net_close_id(id_)
	}
	return cx.mk_null()
}
