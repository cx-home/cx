module cx

// operator_arity.v — the operand counts the reserved operator heads admit
// (code.md §6.5), in ONE table (cx-private#1821 §14, gap-290; GAPS-2).
//
// The evaluator refuses an operator head given the wrong number of operands —
// `[!= 1 1 1]` answers `[!=] wrong arity — expected exactly two operand(s)` —
// and `cx lint` reports the same call before it runs (CX-L014). Both read this
// table: the evaluator's eval_operator_element asks `operator_arity` for the
// count and for the refusal's wording, and lint asks it for the same count, so
// the two cannot drift. An ordered comparison of three or more operands is a
// CHAIN (`[<= a b c]`, GAPS-1 #1810 §18), not an arity fault, so its row has no
// upper bound; so is `=` (`[= a b c]`, cx-private#1843 §23), never `!=`.

// OperatorArity is one reserved operator head's admitted operand count:
// `min` ≤ n ≤ `max` (`max` < 0: no upper bound), and `expected`, the words the
// refusal names the count with ("[op] wrong arity — expected <expected>
// operand(s)").
pub struct OperatorArity {
pub:
	min      int
	max      int
	expected string
}

// operator_arity answers the row for a reserved operator head, none for any
// other head.
pub fn operator_arity(op string) ?OperatorArity {
	return match op {
		'+', '*', '-', '/', 'and', 'or' {
			OperatorArity{
				min:      1
				max:      -1
				expected: 'one or more'
			}
		}
		'%' {
			OperatorArity{
				min:      2
				max:      2
				expected: 'two'
			}
		}
		'!=' {
			OperatorArity{
				min:      2
				max:      2
				expected: 'exactly two'
			}
		}
		'~' {
			OperatorArity{
				min:      2
				max:      3
				expected: 'two or three'
			}
		}
		'=', '<', '<=', '>', '>=', 'union', 'intersect', 'except' {
			OperatorArity{
				min:      2
				max:      -1
				expected: 'two or more'
			}
		}
		'not' {
			OperatorArity{
				min:      1
				max:      1
				expected: 'exactly one'
			}
		}
		else {
			none
		}
	}
}

// admits reports whether `n` operands are within the row's count.
pub fn (a OperatorArity) admits(n int) bool {
	return n >= a.min && (a.max < 0 || n <= a.max)
}
