# `cx-stdlib/math` — numeric utilities

```cx
[module-meta name=math ring=1 tier=A status=current
  [standard ref='IEEE 754' title='Floating point']]
```

**Status:** Current

Normative reference for the `cx-stdlib/math` sub-package.

---

## §1. Scope

`cx-stdlib/math` covers numeric utilities across CXDM's int / float scalar kinds: basic arithmetic, powers / logs / roots, trigonometry, statistics, bit operations, predicates, number theory, special constants, and explicit modular arithmetic.

Decimal arbitrary-precision support is gated on cap bit 11 ([`spec/03-approved/core/abi.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/abi.md)); currently only basic ops are supported on decimals.

## §2. Type model

| CX type | Operations | Notes |
|---|---|---|
| `int` | Signed 64-bit | Overflow raises `CXER3000 E_MATH_OVERFLOW` (checked by default); explicit modular arithmetic via `wrapping-*` (§3.9) |
| `float` | IEEE 754 double | NaN, infinity, denormals representable |
| `decimal` | Arbitrary precision | Cap bit 11; basic ops only |

Mixed int + float arithmetic promotes to float.

### Type-preserving promotion (blanket rule)

- **Closed over ints → return int.** `abs`, `sign`, `min`, `max`, `clamp`, `gcd`, `lcm`, `factorial`, and all bit operations.
- **Exact integer root → int or bigint.** `isqrt`, `iroot` (§3.2).
- **Inherently real → return float.** `sqrt`, `cbrt`, `exp`, `log` / `log2` / `log10` / `log-base`, trig (§3.3), and all statistics. `pow` is exact for an exact integer base to a non-negative int exponent and float otherwise (§3.2).
- **Rounding: float → int.** `floor`, `ceiling`, `round`, `round-half-up`, `round-half-even`, `truncate`. Exception: `round-to(x, places)` keeps its operand's kind — a float answers a float, a decimal a decimal, an int or a bigint its own kind (§4.4).
- **Mixed int + float → float.** Any mix promotes (e.g. `[+ 1 2.5] → 3.5`).

`abs`, `sign`, `min`, `max`, `clamp` carry `[returns any]` in §3 because they preserve the operand kind (int in → int out, float in → float out). `min`, `max` and `clamp` answer the member or operand they select **in its own kind** when ints and floats mix — `[$math:max (-1.5e0, 0)]` and `[$math:clamp -1.5e0 0 1.0e9]` are the int `0` (GAPS-2; case program-gap1818-241b-min-max-member-kind-every-surface).

## §3. Public function surface

### §3.1. Basic

```
[?def abs              scope=public pure [returns any]   ($x::any) ...]
[?def sign             scope=public pure [returns int]   ($x::any) ...]
[?def floor            scope=public pure [returns int]   ($x::float) ...]
[?def ceiling          scope=public pure [returns int]   ($x::float) ...]
[?def round            scope=public pure [returns int]   ($x::float) ...]
[?def round-half-up    scope=public pure [returns int]   ($x::float) ...]
[?def round-half-even  scope=public pure [returns int]   ($x::float) ...]
[?def round-to         scope=public pure [returns any]   ($x::any $places::int $opts::map {}) ...]
[?def round-sig        scope=public pure [returns any]   ($x::any $figures::int $opts::map {}) ...]
[?def truncate         scope=public pure [returns int]   ($x::float) ...]
[?def max              scope=public pure [returns any]   ($xs::[sequence any]) ...]
[?def min              scope=public pure [returns any]   ($xs::[sequence any]) ...]
[?def clamp            scope=public pure [returns any]   ($x::any $lo::any $hi::any) ...]
[?def div-decimal      scope=public pure [returns any]   ($a::any $b::any $ctx::map) ...]
[?def floor-div        scope=public pure [returns any]   ($a::any $b::any) ...]
[?def floor-mod        scope=public pure [returns any]   ($a::any $b::any) ...]
```

- `round` — banker's rounding (half-to-even per IEEE 754) is the default: `round(0.5)=0`, `round(1.5)=2`, `round(2.5)=2`.
- `round-half-up` — commercial rounding (half-away-from-zero): `round-half-up(0.5)=1`, `round-half-up(-0.5)=-1`.
- `round-half-even` — explicit alias for default `round`.
- `round-to(x, places)` — the float **nearest** `x` rounded half away from zero to `places` decimal places (negative `places` round to a power of ten), computed on the float's exact decimal value and read back correctly rounded, at any `places` — never by scaling with `10^places` in floats (`[$math:round-to 3.0030000001e-26 29]` is `3.003e-26`; a places count past every float's digits leaves `x` unchanged) (GAPS-2; cases math-gap1818-231-round-to-nearest-float, -231b).
- `round-sig` — rounds to `figures` significant figures and keeps the kind (Python's `float(f"{x:.{N-1}e}")`): the exact value — a float's exact binary expansion — rounds at its own decimal exponent by div-decimal's significant-digit rule, a carry to the next power of ten keeping `figures` figures (`[$math:round-sig 1.23456e24 5]` is `1.2346e24`, `[$math:round-sig 9.996e0 3]` is `1.0e1`, `[$math:round-sig 123456 2]` is `120000`); half away from zero, as `round-to`, unless `{mode: …}` names a div-decimal mode. A float answers the nearest float, a decimal a decimal, an int or bigint its kind; zero answers itself; a figure count below 1 or past 100 000 refuses `CXER0108`, another options key `CXER0100` (GAPS-1; case math-round-sig-gaps, math-doc-round-sig-gaps, gap-250).
- `truncate` — toward zero.
- `round`, `round-half-up`, `round-half-even` and `truncate` of a NaN or infinite float raise `CXER3003 E_MATH_DOMAIN_ERROR` — it has no integer value; a float at or past 2^63 in magnitude is already integral and answers its exact `bigint` (GAPS-2; case math-gap1818-224c-math-rounding-no-int-value).
- `div-decimal` — exact division of `$a` by `$b` under the explicit rounding context `$ctx` — the §4.4 precision+mode division context (`math-117-div-decimal-rounding-context`; an unknown mode refuses `CXER3002` and a zero divisor `CXER0101`, `math-118-div-decimal-negatives`). The context names what it fixes, as SQL's `DECIMAL(p, s)` and Python's decimal name it *(RULED: GAPS-1, #1810 §16)*: `{scale: N mode: …}` rounds to **N digits after the point**, keeping every integer digit (`math-168-div-decimal-scale-names-places-after-the-point`); `{precision: N mode: …}` rounds to **N significant digits** (N ≥ 1) — after the point for a small quotient (`1/30000` at 2 is `0.000033`, `math-166-gap-div-decimal-precision-counts-significant-digits`), at a power of ten before it when the quotient has more integer digits (`12345/7` at 2 is `1800`), a carry to the next power re-rounding one place coarser (`9.996` at 3 is `10.0`) (`math-167-div-decimal-precision-keeps-no-extra-integer-digits`). A context names exactly one of `scale` and `precision`, with a `mode`; both, or neither, refuses `CXER0108`, and so does a `scale` or `precision` past 100 000 digits, the bound of an exact division (as `pow`'s result is bounded; case `math-div-decimal-digit-bound-gaps`) (`math-169-div-decimal-one-rounding-context`). `mode` is one of `:half-up | :half-even | :down | :up`, `:down` toward zero and `:up` away from it. The options key set is closed: a `$ctx` key other than `scale` / `precision` / `mode` is refused by name with `cx-err:CXER0100`, the message naming the key and the keys taken (README §4.1; cx-private#1812, case `math-130`; RULED: GAPS-1).
- Cost of exact arithmetic: `bigint` and `decimal` addition, subtraction and multiplication by a small factor cost time linear in the operands' digits at a small constant (eight digits a step), and a division — `div-decimal`, `%`, `$idiv` — by a long divisor runs long division on machine words, never a trial product per quotient digit; the answers are unchanged, byte for byte (cx-private#1820 §6 and §10; `math-bigint-add-gap271-cost-per-word`, `math-div-decimal-gap275-long-divisor-cost`).
- `floor-div` / `floor-mod` — floored division and modulo over `int` and `bigint`, and over `float` and `decimal` (Python's `//` and `%`): `floor-div(a, b)` rounds the quotient toward negative infinity and `floor-mod(a, b)` takes the sign of the divisor `b`, so `a = b × floor-div(a, b) + floor-mod(a, b)` for every sign, where `%`, `$mod`, `$div` and `$idiv` truncate toward zero and take the dividend's sign (`[$math:floor-div -7 2]` is `-4`, `[$math:floor-mod -1 1440]` is `1439`, `[$math:floor-mod 7 -2]` is `-1`). Both are exact at any size — never through a binary float (`[$math:floor-div -9007199254740993 2]` is `-4503599627370497`) — and answer an `int` while the result fits int64 and a `bigint` past it: the one int64 cell whose quotient leaves int64, `floor-div(-9223372036854775808, -1)`, **promotes** to the bigint `9223372036854775808` rather than refusing `CXER3000`. A `float` or `decimal` operand is floored by the same rule (RULED: STREAM-1, cx-private#1843 §16): with a `float` operand both compute in binary floating point as Python's float `//` and `%` do, answering floats (`[$math:floor-mod -9.0e1 360]` is `2.7e2`, `[$math:floor-div -9.0e1 360]` is `-1.0e0`); with a `decimal` and no float the remainder is the EXACT decimal (`[$math:floor-mod -90.5 360]` is `269.5`) and the quotient the exact integer floor, an `int` or `bigint` (`math-gap-316-floor-mod-float-and-decimal`). A zero divisor refuses `CXER0101` as `$div` and `$mod` do; an operand that is not a number refuses `CXER0100` (`math-134-floor-div-signs-and-promotion`, `math-135-floor-mod-divisor-sign`, `math-136-floor-div-mod-refusals`; GAPS-1; case math-133-floor-div-mod, gap-112-floored-div-mod).

### §3.2. Powers, logs, roots

```
[?def pow      scope=public pure [returns any]   ($base::any $exp::any) ...]
[?def sqrt     scope=public pure [returns float] ($x::float) ...]
[?def isqrt    scope=public pure [returns any]   ($n::any) ...]
[?def iroot    scope=public pure [returns any]   ($n::any $k::any) ...]
[?def cbrt     scope=public pure [returns float] ($x::float) ...]
[?def sqrt-decimal scope=public pure [returns any] ($x::any $ctx::map) ...]
[?def hypot    scope=public pure [returns float] ($x::float $y::float *$more) ...]
[?def frexp    scope=public pure [returns [sequence any]] ($x::float) ...]
[?def ldexp    scope=public pure [returns float] ($m::float $e::int) ...]
[?def exp      scope=public pure [returns float] ($x::float) ...]
[?def log      scope=public pure [returns float] ($x::float) ...]
[?def log2     scope=public pure [returns float] ($x::float) ...]
[?def log10    scope=public pure [returns float] ($x::float) ...]
[?def log-base scope=public pure [returns float] ($x::float $base::float) ...]
```

`log` is natural (base e). Domain errors return NaN per IEEE 754 (never raise) — save `isqrt`'s below, which is exact and refuses.

`isqrt` — the **exact integer square root** of a non-negative `int` or `bigint`: the largest integer `r` with `r × r ≤ n` (Python's `math.isqrt`), computed in exact integer arithmetic, never through a binary float — `[$math:isqrt 999999999999999999]` is `999999999`, where the float route `[$math:floor [$math:sqrt …]]` answers `1000000000`; `[$math:isqrt 16]` is `4`, `[$math:isqrt 17]` is `4`. It answers an `int` while the root fits int64 — always, for an `int` argument — and a `bigint` past it (`[$math:isqrt 340282366920938463463374607431768211456]` is `18446744073709551616`). A negative argument refuses `CXER3003 E_MATH_DOMAIN_ERROR`; a `float` or `decimal`, integral or not, refuses `CXER0100` (`$math:floor` or `[cast]` it first, or take `sqrt`'s float root) (GAPS-1, cx-private#1813 §6; cases math-170-isqrt-exact, math-171-isqrt-boundaries-and-bigint, math-172-isqrt-refusals, math-doc-isqrt-gaps, gap-037-isqrt).

`iroot` — the **exact integer k-th root** of a non-negative `int` or `bigint`: the largest integer `r` with `r^k ≤ n`, by `isqrt`'s rule for any degree `k` (an `int` ≥ 1), in exact integer arithmetic at any size — `[$math:iroot 27 3]` is `3`, `[$math:iroot 26 3]` is `2`, `[$math:iroot [$pow 10 60] 3]` is `[$pow 10 20]`; `[$math:iroot n 2]` is `isqrt(n)` and `[$math:iroot n 1]` is `n`. An `int` while the root fits int64, a `bigint` past it. A negative `n` refuses `CXER3003 E_MATH_DOMAIN_ERROR`; a `float` or `decimal` `n`, or a `k` that is not an `int` ≥ 1, refuses `CXER0100` (RULED: STREAM-1, cx-private#1843 §15; cases math-gap-315-integer-root, math-doc-iroot-example).

`pow` — and the builtin `[$pow]`, its body — answers the **exact** power when the base is an exact number (`int`, `bigint` or `decimal`) and the exponent a non-negative `int`: over an `int` base an `int` while the power fits int64 and a `bigint` past it; over a `bigint` base a `bigint`, as `*` keeps the kind (`[$kind-of [$pow [cast 9 :bigint] 19]]` is `:bigint`; RULED: STREAM-1, cx-private#1843 §25, `math-gap-323-pow-keeps-bigint`); over a `decimal` base the exact decimal `*` answers (`[$pow 1.13 2]` is `1.2769`; cx-private#1843 §22, `math-gap-320-pow-decimal-exact`); computed in exact integer arithmetic, never through a binary float (`[$math:pow 3 4]` is `81`, `[$math:pow 2 63]` is `9223372036854775808`, `[$math:pow 9 39]` is `16423203268260658146231467800709255289`; `0^0` is `1`). Over an `int` base, a negative `int` exponent or a `float` operand answers the float power as before (`[$math:pow 2 -1]` is `5.0e-1`, `[$math:pow 2.0e0 3]` is `8.0e0`; `math-131-pow-exact-int-boundary`, `math-132-pow-exact-builtin-and-bigint`); a `decimal` exponent, a `decimal` base with a negative or non-`int` exponent, a `bigint` exponent, or a `bigint` base with a negative or `float` exponent keeps the §4.4 `CXER3002` refusal; and an exact power wider than 2^20 bits refuses `CXER3000` rather than exhaust memory (GAPS-1; case math-130-pow-exact-int, gap-103-exact-int-power) — the width is the power's own, `floor(e·log2|b|) + 1` bits, so a power exactly 2^20 bits wide answers, and the refusal names the width it measured (STREAM-1, cx-private#1825; `math-1825-pow-exact-bound-is-the-true-width`).

`sqrt-decimal` is the square root of an exact operand (`int`, `bigint` or `decimal`) under the div-decimal rounding context (§3.1, Python's `Decimal.sqrt` under a context): `{scale: N mode: …}` rounds to N digits after the point, `{precision: N mode: …}` to N significant digits, `mode` one of `:half-up | :half-even | :down | :up` — every mode rounds the EXACT root, computed over big integers, never through a float (`[$math:sqrt-decimal 2 {scale: 10, mode: :down}]` is `1.4142135623`, `[$math:sqrt-decimal 2.25 {scale: 3, mode: :half-even}]` is `1.500`). The context refuses as div-decimal's does — exactly one of `scale` / `precision`, a `mode`, at most 100 000 digits, `CXER0108` otherwise, an unknown key `CXER0100` by name; a negative operand refuses `CXER3002` (it has no real root), and so does a float operand (`[cast]` is the only bridge, L44). `sqrt` stays the float lane (GAPS-1; case math-decimal-sqrt-gaps, math-decimal-sqrt-context-gaps, math-doc-sqrt-decimal-gaps, gap-247).

`hypot` is the Euclidean length of two or more coordinates (Python's `math.hypot`): `[$math:hypot 3.0e0 4.0e0]` is `5.0e0`, `[$math:hypot 2.0e0 3.0e0 6.0e0]` is `7.0e0`. Every coordinate is scaled by one power of two before it is squared, so the squares neither overflow nor underflow (`[$math:hypot 3.0e300 4.0e300]` is `5.0e300`); an int coordinate reads as its float, an infinite one answers `+inf`, and a decimal or bigint keeps the §4.4 refusal (GAPS-1; case math-hypot-gaps, math-hypot-coordinates-and-scale-gaps, math-doc-hypot-gaps, gap-248).

`frexp` and `ldexp` are a float's binary decomposition and its inverse (C's and Python's): `[$math:frexp x]` answers the pair `(m, e)` with `x = m × 2^e` and `0.5 ≤ |m| < 1`, exactly (`[$math:frexp 8.0e0]` is `(5.0e-1, 4)`, a subnormal included); `±0`, an infinity and NaN answer `(x, 0)`. `[$math:ldexp m e]` is `m × 2^e`, exact while the result is a normal float, an infinity or zero past the float range; `e` must be an `int` (`CXER0100` otherwise). An `int` operand reads as its float and a `decimal` or `bigint` keeps the §4.4 refusal (cx-core-code#204; case math-core204-frexp-ldexp).

### §3.3. Trigonometry

```
[?def sin        scope=public pure [returns float] ($x::float) ...]
[?def cos        scope=public pure [returns float] ($x::float) ...]
[?def tan        scope=public pure [returns float] ($x::float) ...]
[?def asin       scope=public pure [returns float] ($x::float) ...]
[?def acos       scope=public pure [returns float] ($x::float) ...]
[?def atan       scope=public pure [returns float] ($x::float) ...]
[?def atan2      scope=public pure [returns float] ($y::float $x::float) ...]
[?def sinh       scope=public pure [returns float] ($x::float) ...]
[?def cosh       scope=public pure [returns float] ($x::float) ...]
[?def tanh       scope=public pure [returns float] ($x::float) ...]
[?def asinh      scope=public pure [returns float] ($x::float) ...]
[?def acosh      scope=public pure [returns float] ($x::float) ...]
[?def atanh      scope=public pure [returns float] ($x::float) ...]
[?def deg-to-rad scope=public pure [returns float] ($deg::float) ...]
[?def rad-to-deg scope=public pure [returns float] ($rad::float) ...]
```

All trig functions take/return radians.

### §3.4. Statistical

```
[?def sum          scope=public pure [returns any]              ($xs::[sequence any]) ...]
[?def product      scope=public pure [returns any]              ($xs::[sequence any]) ...]
[?def mean         scope=public pure [returns any]              ($xs::[sequence any]) ...]
[?def median       scope=public pure [returns any]              ($xs::[sequence any]) ...]
[?def mode         scope=public pure [returns any]              ($xs::[sequence any]) ...]
[?def multimode    scope=public pure [returns [sequence any]]   ($xs::[sequence any]) ...]
[?def stddev       scope=public pure [returns float]            ($xs::[sequence any]) ...]
[?def variance     scope=public pure [returns float]            ($xs::[sequence any]) ...]
[?def stddev-pop   scope=public pure [returns float]            ($xs::[sequence any]) ...]
[?def variance-pop scope=public pure [returns float]            ($xs::[sequence any]) ...]
[?def percentile   scope=public pure [returns float]            ($xs::[sequence any] $p::float) ...]
[?def quantile     scope=public pure [returns float]            ($xs::[sequence any] $q::float) ...]
[?def correlation  scope=public pure [returns float]            ($xs::[sequence float] $ys::[sequence float]) ...]
[?def covariance   scope=public pure [returns float]            ($xs::[sequence float] $ys::[sequence float]) ...]
```

- `sum` / `product` — an int for all-int members, else a float; the empty
  sequence answers the int `0` (sum) and the int `1` (product), as the builtin
  `[$sum ()]` answers `0`, so the kind of the answer never depends on the
  input's length (math-empty-product-sum-001) *(RULED: GAPS-1)*. Over ints both
  are **checked** as `+`, `*` and `$sum` are (§4.1): a sum or product that does
  not fit int64 refuses `CXER3000 E_MATH_OVERFLOW`, never wraps modulo 2^64; a
  `bigint` or `decimal` member folds the whole sequence exactly (the core heads'
  exact lane: `decimal` when any member is a decimal, `bigint` otherwise), so a
  `bigint` 1 among the members makes a product past int64 exact; a `float`
  among exact members refuses `CXER0100` (GAPS-2; cases
  math-gap1818-222-product-overflow-refused, -222b, gap-222-product-overflow-refused).
- `median` — of an odd-length sequence, its **middle member** in its own kind (Python's `statistics.median([0])` is the int `0`; `[$math:median [2, 70, 6, 50, 20, 8, 4]]` is `8`); of an even-length one, the float mean of the two middle members (GAPS-2; cases math-gap1818-242-median-keeps-member, -242b, gap-242-median-keeps-member).
- `stddev` / `variance` — sample (N-1); `stddev-pop` / `variance-pop` — population (N).
- `covariance` — sample (N-1), consistent with `stddev` / `variance`.
- `mode` — most-frequent value; ties resolve to the smallest tied value (deterministic).
- `multimode` — all modes (values tied at max frequency), sequence sorted ascending.
- `mode` and `multimode` take members of any kind, not numbers only (Python's `statistics.multimode(["x", "x", "y", "y", "z"])` is `["x", "y"]`): a sequence of ints and floats keeps the numeric lane; any other member — a string, an atom, a decimal, a bigint — is tallied under `=`, the ties ordered ascending by the `[$sort]` arrangement, `mode` answering the least of them in its own kind (GAPS-1; case math-multimode-strings-gaps, math-mode-any-scalar-kind-gaps, gap-246).
- `percentile(xs, p)` — `p` in `[0, 100]`; `quantile(xs, q)` — `q` in `[0, 1]`.
- `correlation` — Pearson coefficient.

Empty sequences raise `CXER3001 E_MATH_EMPTY_SEQUENCE` for mean/median/mode/etc.

### §3.5. Bit operations

```
[?def bit-and         scope=public pure [returns any] ($a::any $b::any) ...]
[?def bit-or          scope=public pure [returns any] ($a::any $b::any) ...]
[?def bit-xor         scope=public pure [returns any] ($a::any $b::any) ...]
[?def bit-not         scope=public pure [returns any] ($x::any) ...]
[?def bit-shift-left  scope=public pure [returns any] ($x::any $n::any) ...]
[?def bit-shift-right scope=public pure [returns any] ($x::any $n::any) ...]
[?def popcount        scope=public pure [returns int] ($x::any) ...]
[?def leading-zeros   scope=public pure [returns int] ($x::any) ...]
[?def trailing-zeros  scope=public pure [returns int] ($x::any) ...]
[?def bit-length      scope=public pure [returns int] ($x::any) ...]
[?def ilog2           scope=public pure [returns int] ($x::any) ...]
```

**§3.7a `bit-length` and `ilog2`.** `bit-length(n)` is the number of bits in `|n|` — Python's `int.bit_length()`: `0` for `0`, `3` for `7` and for `-7`, `64` for int64's minimum — over `int` and `bigint` alike. `ilog2(n)` is the exact `floor(log2 n)` for `n >= 1` (`bit-length(n) - 1`), at any width, where `log2` answers a float; `n < 1` refuses `CXER3003 E_MATH_DOMAIN_ERROR`. An operand that is not an integer refuses `CXER0100` (GAPS-2; cases math-gap1818-237-bit-length, -237b, gap-237-bit-length).

64-bit integer operations over `int`; `bit-shift-right` is arithmetic (sign-extending). **Over a `bigint`** every bit operation answers exactly, as Python's `int` does: `bit-and`, `bit-or`, `bit-xor`, `bit-not` and the shifts in two's complement sign-extended without bound (a right shift floors: `-5 >> 1` is `-3`), `popcount` of a non-negative `bigint`, `trailing-zeros` of any non-zero one; a `bigint` whose value fits int64 answers exactly as the `int` of that value (`int` and `bigint` differ only in size), and a result is an `int` while it fits int64 and a `bigint` past it. The widths a `bigint` past int64 lacks refuse `CXER3003 E_MATH_DOMAIN_ERROR` by name — `popcount` of a negative one (no 64-bit two's-complement image) and `leading-zeros` of any (`bit-length`, §3.7a, is its width); a `decimal` or `float` operand is refused by the operand-kind fault below (GAPS-2; cases math-gap1818-236-bit-ops-over-bigint, -236b, gap-236-bit-ops-over-bigint).

**`bit-shift-left` is checked** as `*` is (§4.1): a shift whose result does not fit int64 — at any count, 64 or more included — refuses `CXER3000 E_MATH_OVERFLOW` (`[$math:bit-shift-left 1 63]` refuses; `[$math:bit-shift-left -1 63]` is `-9223372036854775808`, which fits); `0` shifts to `0` at any count. The modular shift is `wrapping-shift-left` (§3.9), beside it as `wrapping-mul` is beside `*`. A `bigint` operand shifts exactly in either direction (GAPS-2; cases math-gap1818-223-shift-overflow-refused, -223b, gap-223-shift-overflow-refused).

Every operand is an int or a bigint (the bigint lane above): a float, a
decimal, a bool or any other kind is refused by the one operand-kind fault (`CXER0100`, "argument N
expects int, got float — operand-kind fault (E_ARG)") — a float is never
truncated toward zero, and the refusal carries no float-cast advice
*(RULED: GAPS-2, cx-private#1821 §2; `math-bit-op-refuses-float-gap278`,
`math-bit-op-refuses-every-non-int-gap278b`)*.

**Shift-count policy.**

- **Count ≥ 64 saturates** the right shift of an int — does not wrap modulo 64: logical right shift → `0`; arithmetic `bit-shift-right(x, n≥64)` → `0` (non-negative `x`) or `-1` (negative `x`). Avoids the platform-dependent shift-count wrap hazard. A left shift by 64 or more of a non-zero int leaves int64 and refuses as above.
- **Negative shift count** raises `CXER3003 E_MATH_DOMAIN_ERROR`.

### §3.6. Predicates

```
[?def is-nan      scope=public pure [returns bool] ($x::any) ...]
[?def is-infinite scope=public pure [returns bool] ($x::any) ...]
[?def is-finite   scope=public pure [returns bool] ($x::any) ...]
[?def is-integer  scope=public pure [returns bool] ($x::any) ...]
[?def is-positive scope=public pure [returns bool] ($x::any) ...]
[?def is-negative scope=public pure [returns bool] ($x::any) ...]
[?def is-zero     scope=public pure [returns bool] ($x::any) ...]
[?def is-close    scope=public pure [returns bool] ($a::float $b::float $opts::map {}) ...]
```

`is-close` is the approximate float comparison (Python's `math.isclose`): `a` and `b` are close when `|a − b| <= max(rel-tol · max(|a|, |b|), abs-tol)`, the tolerances named in the options map — `{rel-tol: …, abs-tol: …}` — and Python's defaults otherwise, `rel-tol` 1e-9 and `abs-tol` 0, so nothing but zero is close to zero unless `abs-tol` says so (`[$math:is-close 1.0e0 1.0000000001e0]` is true). Equal values are close, equal infinities included; an infinity is close to nothing else, NaN to nothing. Another options key refuses `CXER0100` by name, a negative or non-number tolerance `CXER0108`, and a decimal or bigint operand the §4.4 `CXER3002` (compare exact values with `=`) (GAPS-1; case math-is-close-gaps, math-is-close-tolerances-gaps, math-doc-is-close-gaps, gap-249).

### §3.7. Number theory

```
[?def gcd       scope=public pure [returns int]  ($a::int $b::int) ...]
[?def lcm       scope=public pure [returns int]  ($a::int $b::int) ...]
[?def is-prime  scope=public pure [returns bool] ($n::int) ...]
[?def factorial scope=public pure [returns any]  ($n::any) ...]
[?def pow-mod   scope=public pure [returns any]  ($base::any $exp::any $mod::any) ...]
```

`factorial(n)` answers `n!` **exactly** for every `n >= 0`, as Python's `math.factorial` does: an `int` through `20!` and a `bigint` past it (`21!` is `51090942171709440000`); `n` may be a `bigint`, or a float or decimal whose value is integral (`5.0` is `5`); a fraction (`3.7`, `2.5`) and a negative `n` refuse `CXER3003 E_MATH_DOMAIN_ERROR`, the fraction named, never truncated (cx-private#1843 §5, `math-gap-305-factorial-fractional-refused`), and a factorial wider than 2^20 bits (the exact `pow`'s bound) refuses `CXER3000 E_MATH_OVERFLOW` (GAPS-2; cases math-gap1818-238-factorial-grows, -238b, gap-238-factorial-grows).

`pow-mod(b, e, m)` is `b^e mod m` — Python's three-argument `pow` — computed by square-and-multiply without forming `b^e`, exact over `int` and `bigint` with no intermediate overflow (`[$math:pow-mod 2 10 1000]` is `24`). The result takes the sign of `m`, as Python's `%` does (`pow-mod(2, 3, -5)` is `-2`); a negative `e` raises the modular inverse of `b` to `-e` (`pow-mod(3, -1, 7)` is `5`), and a `b` with no inverse modulo `m` refuses `CXER3003`; `|m| = 1` answers `0`; `m = 0` refuses `CXER0101` as `$mod` does; an operand that is not an integer refuses `CXER0100`. The answer is an `int` while it fits int64 and a `bigint` past it (GAPS-2; cases math-gap1818-239-pow-mod, -239b, gap-239-pow-mod).

**`is-prime` algorithm.** Trial division for small `n`, then **deterministic Miller-Rabin** with fixed witness set `{2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37}`. This witness set is provably exact for all `n < 3.317 × 10^24`, covering the entire int64 range. Result is exact (no probabilistic false positives) and binding-portable (no randomness).

### §3.8. Constants

```
[?def pi       scope=public pure [returns float] () ...]
[?def e        scope=public pure [returns float] () ...]
[?def tau      scope=public pure [returns float] () ...]
[?def golden   scope=public pure [returns float] () ...]
[?def infinity scope=public pure [returns float] () ...]
[?def nan      scope=public pure [returns float] () ...]
[?def epsilon  scope=public pure [returns float] () ...]
```

`tau = 2π`; `golden = (1 + √5) / 2`; `epsilon` = float64 machine epsilon.

### §3.9. Explicit modular arithmetic

```
[?def wrapping-add scope=public pure [returns int] ($a::int $b::int) ...]
[?def wrapping-sub scope=public pure [returns int] ($a::int $b::int) ...]
[?def wrapping-mul scope=public pure [returns int] ($a::int $b::int) ...]
[?def wrapping-pow scope=public pure [returns int] ($base::int $exp::int) ...]
[?def wrapping-shift-left scope=public pure [returns int] ($x::int $n::int) ...]
```

`wrapping-*` performs explicit two's-complement modular arithmetic over int64 (wrap modulo `2^64`) and never raises. The escape hatch from checked-by-default (§4.1) for code that wants wrap-around: hashing, checksums, PRNGs, deliberate modular math. `wrapping-add(i64-max, 1) → i64-min`. `wrapping-shift-left(x, n)` drops the bits shifted past bit 63 (`wrapping-shift-left(1, 63) → i64-min`) and answers `0` for a count of 64 or more (GAPS-2; case math-gap1818-223b-shift-checked-wrapping-and-bigint).

### §3.10. Complex numbers

```
[?def complex   scope=public pure [returns element] ($re::any $im::any) ...]
[?def real      scope=public pure [returns float] ($z::any) ...]
[?def imag      scope=public pure [returns float] ($z::any) ...]
[?def c-add     scope=public pure [returns element] ($a::any $b::any) ...]
[?def c-sub     scope=public pure [returns element] ($a::any $b::any) ...]
[?def c-mul     scope=public pure [returns element] ($a::any $b::any) ...]
[?def c-div     scope=public pure [returns element] ($a::any $b::any) ...]
[?def c-abs     scope=public pure [returns float] ($z::any) ...]
[?def c-arg     scope=public pure [returns float] ($z::any) ...]
[?def c-conj    scope=public pure [returns element] ($z::any) ...]
[?def c-exp     scope=public pure [returns element] ($z::any) ...]
[?def c-log     scope=public pure [returns element] ($z::any) ...]
[?def c-sqrt    scope=public pure [returns element] ($z::any) ...]
[?def c-pow     scope=public pure [returns element] ($a::any $b::any) ...]
```

A complex number is the value `[complex re=R im=I]` — an element whose two attributes are floats — made by `[$math:complex R I]` (each part an `int` or a `float`) and read by `real` and `imag` (cx-core-code#184, the owner's working shape (a): a value surface in this module; no cxdm kind and no change to the core `+ - * /` heads, which refuse a complex as they refuse any element). Every `c-` verb takes a complex or a number on each side, a number being the complex with that real part and a zero imaginary part, and answers what Python's `complex` arithmetic and `cmath` answer on the same float parts: `c-add` / `c-sub` / `c-mul` part by part; `c-div` by CPython's scaled division, a zero divisor refusing `CXER0101` as `/` does; `c-abs` the modulus (`hypot`), `c-arg` the phase in (−π, π] (`atan2`); `c-conj` the conjugate; `c-exp`, `c-log` (the principal branch; `c-log` of zero refuses `CXER3003`) and `c-sqrt` (the principal root, the sign of a zero imaginary part kept); `c-pow` CPython's power — an integral real exponent of magnitude at most 100 by squaring, `0 ** 0` = 1, zero to a negative or complex power refusing `CXER3003`, otherwise through the polar form. An operand that is neither a complex nor an `int` or `float` — a `decimal` and a `bigint` included, this being the float lane — refuses `CXER0100` naming it. Idiom 77 — `x = −2 + 3i`, multiplied by `i` — is `[$math:c-mul [$math:complex -2 3] [$math:complex 0 1]]`, `[complex re=-3.0e0 im=-2.0e0]` (case math-core184-complex-numbers).

## §4. Edge cases and policy

### §4.1. Overflow behavior

int64 arithmetic is **checked by default**. The operators `+`, `-` and `*` raise `CXER3000 E_MATH_OVERFLOW` when the result does not fit in signed 64-bit — uniformly across all call surfaces. No silent wrap on bare operators. `pow` over exact integers does not overflow: past int64 it answers the exact `bigint` (§3.2; GAPS-1, case math-131-pow-exact-int-boundary, gap-103-exact-int-power).

For deliberate modular arithmetic, use `wrapping-*` (§3.9). Float overflow yields ±infinity (IEEE 754). Decimal overflow raises `CXER3000`.

### §4.2. NaN propagation

Operations with NaN return NaN (IEEE 754). Comparisons with NaN return false. `is-nan` is canonical detection.

### §4.3. Integer / float mixing

Mixed-type ops promote to float. `[+ 1 2.5]` returns `3.5`. Statistical ops return float for int/float input; an exact-family operand refuses per §4.4.

### §4.4. Decimal support

Cap bit 11 gates decimal-typed values. This module is the FLOAT lane: a `$math:` verb whose computation runs in binary float refuses an exact-family (decimal / bigint) operand with `CXER3002 E_MATH_DECIMAL_NOT_SUPPORTED` — including operands reached inside a sequence argument (a statistical verb refuses a decimal item rather than skipping or converting it; RULED: CO-14/CO-18). Three named carve-outs answer exactly instead of refusing (measured at v0.17.0, the discipline shipped since I1 — version-literal-ok; the second extended to ten verbs by RULED: MEXA-1, the third added by GAPS-1):

- `$math:div-decimal`, which exists to take decimals as the explicit precision+mode division context (`math-117-div-decimal-rounding-context`), `$math:floor-div` / `$math:floor-mod`, exact over `int` and `bigint` by their §3.1 rule (`math-134-floor-div-signs-and-promotion`), and `$math:isqrt`, exact over `int` and `bigint` by its §3.2 rule, a `decimal` refused `CXER0100` there (GAPS-1; `math-171-isqrt-boundaries-and-bigint`);
- the eleven magnitude/integral verbs — `abs`, `floor`, `ceiling`, `min` and `max`, which share the core heads' exact implementation and answer on the exact lane exactly as their core spellings do (`[$math:abs 2.50]` is `2.50`; a bigint passes through), and `sign`, `round`, `truncate`, `clamp`, `gcd` and `lcm`, which answer exactly by their own §3 rule:
  - `sign` answers the int `-1`, `0` or `1` (`math-123-sign-exact`);
  - `round` rounds half-to-even, as §3.1 states it for every kind — `[$math:round 2.5]` is `2`, where the core `[$round 2.5]` rounds half-away-from-zero to `3` — and so does its alias `round-half-even` (`math-124-round-exact-half-even`);
  - `truncate` rounds toward zero (`math-125-truncate-exact`);
  - `clamp` answers the operand it selects, unchanged, as the core `min`/`max` answer the item they select (`[$math:clamp 2.50 1 3]` is `2.50`; `math-126-clamp-exact-selects-operand`), and a float among its operands refuses `CXER0100` as the core heads refuse the decimal↔float mix (`math-127-clamp-exact-float-mix-refuses`);
  - `gcd` is defined over the integers: an integral decimal answers as its integer and a fractional one refuses `CXER3002` (`math-128-gcd-exact`, `math-129-gcd-fractional-decimal-refuses`); `lcm` answers on the same lane, `|a| / gcd(a, b) * |b|` and `0` when either operand is `0` (cx-core-code#182; `math-core182-lcm-exact`). Over two `int` operands `lcm` stays checked: a result past int64 refuses `CXER3000` (`math-113-lcm-overflow`).

  An integral result is an `int` when it fits int64 and a `bigint` otherwise, and a bigint passes through `round` and `truncate` unchanged (`math-124-round-exact-half-even`, `math-125-truncate-exact`, `math-128-gcd-exact`).
- `pow` with a `bigint` base and a non-negative `int` exponent, which answers the exact power as §3.2 states (GAPS-1; case math-132-pow-exact-builtin-and-bigint, gap-103-exact-int-power).
- `sum` and `product`, which fold a sequence holding a `bigint` or `decimal` member exactly as §3.4 states (GAPS-2; case math-gap1818-222b-sum-and-product-checked-and-exact).
- `pow-mod`, exact over `int` and `bigint` (§3.7; GAPS-2, case math-gap1818-239b-pow-mod-signs-inverse-and-width).
- `factorial`, which takes a `bigint` `n` and answers a `bigint` past `20!` (§3.7; GAPS-2, case math-gap1818-238b-factorial-bounds-and-kinds).
- the bit operations (`bit-and`, `bit-or`, `bit-xor`, `bit-not`, `bit-shift-left`, `bit-shift-right`, `popcount`, `leading-zeros`, `trailing-zeros`, `bit-length`, `ilog2`), which answer over a `bigint` exactly as §3.5 states (GAPS-2; case math-gap1818-236b-bit-ops-bigint-twos-complement).
- `mean` and `median` over a sequence holding a decimal or a bigint, which answer exactly, as `$avg` does (Python's `statistics.mean` takes Decimals): the mean is the exact sum divided by the count — a decimal when any member is a decimal, a bigint otherwise — and a non-terminating mean refuses `CXER3002` naming `div-decimal`, as `$avg` refuses it (CO-17); the median of an odd count is the middle member itself, of an even count the exact half-sum of the middle two; a float among the members refuses `CXER0100` (the L44 mix). A sequence of ints and floats keeps the float lane (GAPS-1; case math-mean-of-decimals-gaps, math-mean-median-exact-kinds-gaps, gap-243).
- `round-to` over a decimal, an int or a bigint, which rounds exactly and keeps the kind (Python's `round(Decimal, n)`, `round(0, 2)` is `0`): a decimal rounds at `places` digits after the point (a negative count at a power of ten) and stays a decimal — `[$math:round-to 1.2345 2]` is `1.23`; an int or a bigint is unchanged at `places` ≥ 0 and rounded to a power of ten below it (`[$math:round-to 1234 -2]` is `1200`). The mode is the float lane's half away from zero unless the options map names one, `{mode: :half-up | :half-even | :down | :up}` as div-decimal takes it; a float given a mode rounds its exact binary value under that mode and answers the nearest float. Any other options key refuses `CXER0100` by name, an unknown mode `CXER3002` (GAPS-1; case math-round-to-exact-kinds-gaps, math-round-to-exact-modes-and-places-gaps, gap-244).
- the numeric predicates `is-nan`, `is-infinite`, `is-finite`, `is-integer`, `is-positive`, `is-negative` and `is-zero` over a decimal or a bigint, which answer exactly, as `sign` does: an exact value is always finite and never NaN, `is-integer` is true when its fractional part is zero (`[$math:is-integer 625.00]` is true, `1.5` false), and the sign tests read its exact sign (GAPS-1; case math-predicates-over-exact-kinds-gaps, math-predicates-every-numeric-kind-gaps, gap-245).

Every other verb refuses (`math-116-transcendental-decimal-refuses`). Exact arithmetic lives on the core heads (`+ - * / % $div $idiv` and the aggregates) per the exact-family rules; `[cast]` is the only decimal↔float bridge. Decimal overflow raises `CXER3000`.

### §4.5. Bit-shift count out of range

Shift count ≥ 64 saturates the int right shifts per §3.5: logical right shift → `0`; arithmetic right shift → `0` (non-negative) or `-1` (negative); `bit-shift-left` of a non-zero int by 64 or more refuses `CXER3000` (§3.5), `wrapping-shift-left` answers `0`. Negative shift count raises `CXER3003`.

## §5. Error codes

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER3000` | `E_MATH_OVERFLOW` | Checked operators `+` / `-` / `*` on int64 overflow; `sum` / `product` of ints past int64 (§3.4); `bit-shift-left` of an int past int64, an exact bigint shift wider than 2^20 bits (§3.5); an exact `pow` wider than 2^20 bits (§3.2); a `factorial` wider than 2^20 bits (§3.7); decimal overflow |
| `CXER3001` | `E_MATH_EMPTY_SEQUENCE` | Statistical functions on empty input |
| `CXER3002` | `E_MATH_DECIMAL_NOT_SUPPORTED` | A float-lane `$math:` verb given an exact-family (decimal / bigint) operand — the carve-outs (`$math:div-decimal`; `floor-div` / `floor-mod` / `isqrt` over bigint; the eleven magnitude/integral verbs `abs`/`floor`/`ceiling`/`min`/`max`/`sign`/`round`/`truncate`/`clamp`/`gcd`/`lcm`; `pow` of a bigint base to a non-negative int exponent) answer exactly instead, and `gcd` refuses a fractional decimal (§4.4) |
| `CXER3003` | `E_MATH_DOMAIN_ERROR` | Negative bit-shift count (§3.5 / §4.5); `popcount` of a negative `bigint` and `leading-zeros` of a `bigint` past int64 (§3.5); `ilog2` of `n < 1` (§3.7a); `factorial` of a negative or fractional `n` (§3.7); `pow-mod` with a negative exponent and a base with no inverse (§3.7); `round` / `round-half-up` / `truncate` (and the core `floor` / `ceiling` / `round`) of a NaN or infinite float (§3.1); `isqrt` and `iroot` of a negative int or bigint (§3.2) |

## §6. Conformance fixtures

Under `conformance/stdlib/math.cxd`:

- Basic vectors: abs / sign / round / floor / ceiling match expected.
- Round banker's: `round(0.5)=0`, `round(1.5)=2`, `round(2.5)=2`.
- Power vectors: `pow(2, 10)=1024` (an exact int), `pow(9, 39)` exact past int64, `pow(2, -1)=0.5`, `sqrt(2)≈1.41421356`.
- Log vectors: `log(e)≈1`, `log10(100)=2`, `log2(1024)=10`.
- Trig identities: `sin(0)=0`, `cos(0)=1`, `tan(π/4)≈1`, `atan2(1, 1)≈π/4`.
- Statistical: standard values for known sequences.
- Correlation between `[1..10]` and `[2..20]` = 1.0.
- Bit ops: `bit-and(0xFF, 0x0F)=0x0F`; popcount of `0xFF` = 8.
- Bit-shift saturation: `bit-shift-left(x, 64) = 0`; arithmetic right shift of negative `x` by ≥ 64 = `-1`.
- Negative shift count raises `CXER3003`.
- Predicates: nan / infinity / finite / integer detection.
- gcd/lcm: `gcd(12, 18)=6`; `lcm(4, 6)=12`.
- `is-prime` deterministic across bindings on Miller-Rabin witness set.
- Factorial: `factorial(0)=1`, `factorial(20)=2432902008176640000` (an `int`), `factorial(21)=51090942171709440000` (a `bigint`, §3.7); only a factorial wider than 2^20 bits raises `CXER3000` (cx-private#1843 §19).
- Checked overflow: `i64-max + 1` raises `CXER3000`; `wrapping-add(i64-max, 1) = i64-min`.
- Empty sequence raises `CXER3001` on mean / median / stddev.
- Constants: `pi≈3.14159265`, `e≈2.71828182`, `tau≈2*pi`, `golden≈1.61803398`.

## §7. Cross-references

- [`spec/03-approved/core/abi.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/abi.md) — cap bit 11 (decimal type).
- [`spec/03-approved/stdlib/random.md`](random.md) — stochastic sampling that feeds statistical functions.
