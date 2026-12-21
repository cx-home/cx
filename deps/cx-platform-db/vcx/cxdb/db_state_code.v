module cxdb

import cx

// The backend's STATE CODE as a first-class attribute of the `CXER1120`
// failure element (core/db_access.md §6.1, RULED: 1494-a).
//
// db_access collapses every run-time failure onto ONE code, CXER1120, with the
// engine's own words passed through as prose. The state code the engine also
// reported — a SQLSTATE, a sqlite result code, a redis error prefix — used to
// exist only INSIDE that prose, so the one reader that must act on it (the
// `kind=db` classifier of platform/connector.md §3.8.3) would have had to parse
// a message string, and a classifier reading a message is a classifier a driver's
// wording change breaks. It is carried as an attribute instead:
//
//   [err code=cx-err:CXER1120 message='E_SQL: near "SELEKT": syntax error (1) (SELEKT 1)' sqlite=1 sqlstate=42]
//
// Three rules from §6.1 shape everything below:
//   - on EVERY failure the backend answered, never omitted because the code is
//     also findable in the message;
//   - the message stays prose, unchanged;
//   - NO backend, NO attribute — a CXER1120 this surface raises before the
//     backend is reached (an unknown or stale handle, the operand-shape
//     refusals of §6's asymmetry) carries none, because there is no backend
//     state to carry. That is what `SqlBackendError` marks: the engine failed,
//     and here is what it said about itself.

// SqlBackendError is the engine-neutral carrier: the backend that failed names
// itself, and `state` is that backend's own state code, verbatim and
// untranslated (§6.1's table says which spelling each backend uses). It is an
// ordinary V error — `msg()` is the engine message the prose keeps — so a
// caller that does not care about the state code needs to know nothing about it.
pub struct SqlBackendError {
	Error
pub:
	backend string // 'sqlite' | 'postgres' | 'mysql' | 'redis'
	state   string // sqlite: the result code, decimal. pg/mysql: the SQLSTATE. redis: the prefix word.
	message string
}

pub fn (e SqlBackendError) msg() string {
	return e.message
}

// sqlite_sqlstate_class maps a sqlite result code onto the two-character
// SQLSTATE CLASS of the same failure. The map is not invented here: it is read
// row by row from platform/connector.md §3.8.3's classification table, whose
// sqlite column and postgres column name the same failure —
//
//   SQLITE_ERROR (1)       syntax error        pg 42601  -> 42
//   SQLITE_BUSY (5)        deadlock            pg 40P01  -> 40
//   SQLITE_LOCKED (6)      deadlock            pg 40P01  -> 40
//   SQLITE_CONSTRAINT (19) constraint          pg 23xxx  -> 23
//
// and 0 for a failure the standard defines no class for, where §6.1 says the
// attribute is ABSENT rather than guessed. An extended result code carries its
// primary code in the low byte (SQLITE_CONSTRAINT_UNIQUE 2067 = 19 | 8<<8), so
// the map is over that byte and an extended code classifies with its family.
fn sqlite_sqlstate_class(result_code int) int {
	return match result_code & 0xff {
		1 { 42 }
		5, 6 { 40 }
		19 { 23 }
		else { 0 }
	}
}

// redis_error_prefix reads the leading PREFIX WORD of a redis error reply —
// `ERR`, `WRONGTYPE`, `NOAUTH`, `WRONGPASS`, … — which RESP defines as the
// reply's own first token and not as a piece of its human text (§6.1). A reply
// with no such token (a transport fault carried as an error string, say) has no
// prefix and gets no attribute: the uppercase shape is the test, so a sentence
// of English never becomes a state code.
fn redis_error_prefix(reply string) string {
	word := reply.trim_space().all_before(' ')
	if word == '' {
		return ''
	}
	for c in word {
		if !((c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`) || c == `_`) {
			return ''
		}
	}
	return word
}

// db_state_attrs is §6.1's table as code: the attributes a failure element
// carries for the backend that reported it. sqlite's result code is a NUMBER
// and is written as one (`sqlite=19`), and so is the class it maps to
// (`sqlstate=23`) — the classes §3.8.3 defines for sqlite are 23, 40 and 42.
// A SQLSTATE the engine itself reports is a five-CHARACTER string and is
// carried verbatim, never through an integer, so `08006` keeps its leading
// zero and `40P01` keeps its letter.
fn db_state_attrs(backend string, state string) []cx.Attribute {
	mut attrs := []cx.Attribute{}
	if state == '' {
		return attrs
	}
	match backend {
		'sqlite' {
			rc := state.int()
			attrs << cx.new_attribute('sqlite', cx.sv_of(i64(rc)), cx.AttributeMeta{})
			cls := sqlite_sqlstate_class(rc)
			if cls != 0 {
				attrs << cx.new_attribute('sqlstate', cx.sv_of(i64(cls)), cx.AttributeMeta{})
			}
		}
		'redis' {
			attrs << cx.new_attribute('redis', cx.sv_of(state), cx.AttributeMeta{})
		}
		else {
			attrs << cx.new_attribute('sqlstate', cx.sv_of(state), cx.AttributeMeta{})
		}
	}
	return attrs
}

// db_err_state_attrs is db_state_attrs over an error VALUE: the attributes are
// the backend's or there are none. Everything this surface raises itself is a
// plain error and lands here as the empty list, which is §6.1's "no backend, no
// attribute" rule with no second place to state it.
fn db_err_state_attrs(e IError) []cx.Attribute {
	if e is SqlBackendError {
		return db_state_attrs(e.backend, e.state)
	}
	return []cx.Attribute{}
}
