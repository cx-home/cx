# `cx-stdlib/time` — date, datetime, time of day, duration

```cx
[module-meta name=time ring=1 tier=A status=current
  [standard ref='ISO 8601' title='Date/time']
  [standard ref='RFC 3339' title='Timestamps']
  [standard ref='RFC 2822' title='Email date']
  [standard ref='RFC 5545' title='RRULE']
  [standard ref='ICU/LDML' title='Formatting']
  [standard ref='IANA TZ' title='Time zones']]
```

**Status:** Current

Normative reference for the `cx-stdlib/time` sub-package.

---

## §1. Scope

`cx-stdlib/time` operates on CXDM's `date` / `datetime` / `time` scalar kinds and the `duration` / `instant` storage-precision refinements (`duration` refines `int`, `instant` refines `datetime`; not new semantic kinds — per [`spec/03-approved/core/cxdm.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/cxdm.md) §2.3) and their wall-clock / monotonic / mockable sources. Coverage:

- Instants — wall-clock and monotonic now.
- Date / datetime construction and decomposition.
- Duration arithmetic.
- Parsing and formatting — ISO 8601 + RFC 3339 / 2822 + ICU/LDML pattern parse and format at the root locale (locale-aware formatting lives in [`cx-stdlib/locale`](locale.md)).
- Timezone handling.
- Calendar arithmetic.
- Business calendars — open hours, holidays and closures, and open-time arithmetic over them (§3.11).
- Mock sources for deterministic-time testing.

`[?sleep]` is a directive (per [`spec/03-approved/core/code.md`](../core/code.md)), not a function — cancellation contract and scheduler integration belong at the language level.

## §2. Type model

| Kind | Representation | Range |
|---|---|---|
| `date` | year + month + day | Year ±9999 |
| `datetime` | date + time-of-day + offset, or no zone at all (zoneless, §2.2) | Same year range |
| `time` | a time of day — hour, minute, second, nanosecond; no date, no zone (§2.3) | 00:00:00 – 23:59:59.999999999 |
| `instant` | UTC-anchored timestamp, nanosecond precision | ~±292 years either side of Unix epoch |
| `duration` | signed nanosecond count | ~±292 years |

An `instant` is carried as its int count of nanoseconds since 1970-01-01T00:00:00Z — what `from-unix`, `from-unix-ms`, `from-unix-ns`, `epoch`, `parse-instant` and `instant-now` answer — and, as a refinement of `datetime`, every verb that reads a datetime reads an instant as that **UTC datetime**: `[$time:format-iso8601 [$time:from-unix 0]]` is `'1970-01-01T00:00:00Z'`, `[$time:year [$time:from-unix 1700000000]]` is `2023`, and `[$time:to-unix-ms [$time:instant-now]]` answers as over `now`. The verbs that already take an instant as an int — `add`, `subtract`, `diff`, `is-before`, `is-after`, `is-same` — keep answering an instant for one (cx-core-code#183, cx-core-code#192; case time-core183-instant-reads-as-utc-datetime).

Duration literals: `100ms`, `5s`, `1h`, `3d`. Date / datetime values come from parse functions on canonical-form strings. Two durations compare by value — their nanosecond counts — whatever text each carries: `[= 1s 1000ms]` is `true` and `[< 999ms 1s]` orders (`time-192`, `time-193`; a duration against a number stays the strict refusal, `time-194`), and `[cast d :int]` answers the count (`time-195`) (RULED: DEQ-1).

### §2.1. Duration vs Period — exact-time vs calendar arithmetic

Time arithmetic splits into two categories:

- **Duration (exact / instant-based).** `add` / `subtract` (with a `duration`) and `add-hours` / `add-minutes` / `add-seconds` operate on the underlying **instant** — they add real elapsed seconds. Across a DST boundary the local wall-clock representation shifts: 1:00 am + `duration-h(1)` across spring-forward renders as 3:00 am local but is exactly 3600 real seconds later.
- **Period (calendar-based).** `add-days` / `add-months` / `add-years` keep the same wall-clock time on a later calendar unit. `add-days($d 1)` lands on the next calendar day regardless of DST. `add-months` / `add-years` apply month-end clamping (§4.1).

### §2.2. Zoneless datetimes

A datetime written with neither `Z` nor an offset (`2015-01-24T22:00:00`) is **zoneless**: a local wall clock — cxdm's offset-less datetime — whose text states no zone. `parse-datetime` keeps it zoneless and `format-iso8601` (as `$string` does) writes it back as it was read, `[$time:format-iso8601 [$time:parse-datetime '2015-01-24T22:00:00']]` is `'2015-01-24T22:00:00'`. Arithmetic keeps it zoneless: `add` / `subtract`, `add-hours` / `add-minutes` / `add-seconds`, `add-days` / `add-months` / `add-years`, and `[cast … :datetime]` of a zoneless string, answer a zoneless datetime. A verb that needs an instant or a zone reads a zoneless datetime as UTC — `to-unix` / `to-unix-ms` / `to-unix-ns`, `diff`, `is-before` / `is-after` / `is-same`, `format-relative`, `timezone-offset` (`0`), `to-utc` and `to-timezone` (both answer a zoned datetime), and the zone-bearing forms `format-rfc3339`, `format-rfc2822` and the LDML `z` / `Z` symbols, which have no zoneless spelling; so a zoneless datetime compares with a zoned one as the UTC wall clock it names. `parse-rfc3339`, `parse-with-format`, `parse-strftime` and `datetime` answer a UTC datetime, and a datetime with a stated `Z` or offset reads and writes exactly as before (GAPS-1; case time-204, time-205, gap-123).

### §2.3. Time of day

A `time` (cxdm.md §2.3, cx-private#1876) is a clock with no date and no zone — `09:30:00`, `23:59:59.5` (lexicon [L24a]). It names no instant, so every verb that pairs it with a `date` or `datetime` — `is-before` / `is-after` / `is-same`, `diff` — refuses `CXER3300` (cast the datetime with `[cast $dt :time]` or `time-of` first). Two times compare by their clock (`[= 07:32:00 07:32:00.0]` is `true`, `<` orders them, a sort and `$distinct` key them by it) and a time equals no string. `add` / `subtract` with a duration **wrap around midnight**, modulo 24 h — `[$time:add 23:30:00 1h]` is `00:30:00` (java.time `LocalTime.plus`, SQL `TIME + INTERVAL`); `diff` of two times is the signed duration between their clocks on one day, `[$time:diff 07:30:00 10:00:00]` is `-2h30m`. `hour` / `minute` / `second` / `nanosecond` read a time's clock; `format-iso8601` writes its canonical image (trailing fractional zeros stripped), `format-with-format` renders the clock symbols (`H h K k m s S a`) and refuses a date or zone symbol (`CXER3303`). Cases time-208 … time-212, program-gap-355.

## §3. Public function surface

### §3.1. Time sources

```
[?def now              scope=public impure [returns datetime] () ...]
[?def today            scope=public impure [returns date]     () ...]
[?def instant-now      scope=public impure [returns instant]  () ...]
[?def monotonic-now    scope=public impure [returns int]      () ...]
[?def utc-now          scope=public impure [returns datetime] () ...]
[?def now-mock         scope=public pure   [returns datetime] ($t::datetime) ...]
[?def today-mock       scope=public pure   [returns date]     ($d::date) ...]
[?def instant-now-mock scope=public pure   [returns instant]  ($i::instant) ...]
[?def mock-advance     scope=public impure [returns null]     ($d::duration) ...]
[?def mock-set         scope=public impure [returns null]     ($t::instant) ...]
```

The `*-mock` variants establish the pinned value; tests typically use the directive-level `$mock` flag rather than calling these directly.

**Frozen by default.** A mocked clock is *frozen*: within a `$mock` scope every `now` / `today` / `instant-now` / `utc-now` returns the same instant until explicitly advanced. `mock-advance($d)` steps the clock by `$d`; `mock-set($t)` re-pins to an absolute instant. Both are no-ops outside a `$mock` scope.

### §3.2. Construction

```
[?def date             scope=public pure [returns date]     ($year::int $month::int $day::int) ...]
[?def datetime         scope=public pure [returns datetime] ($year::int $month::int $day::int $hour::int $minute::int $second::int) ...]
[?def datetime-with-tz scope=public pure [returns datetime] ($year::int $month::int $day::int $hour::int $minute::int $second::int $tz::string) ...]
[?def from-unix        scope=public pure [returns instant]  ($unix-seconds::int) ...]
[?def from-unix-ms     scope=public pure [returns instant]  ($unix-millis::int) ...]
[?def from-unix-ns     scope=public pure [returns instant]  ($unix-nanos::int) ...]
[?def epoch            scope=public pure [returns instant]  () ...]
[?def time             scope=public pure [returns time]     ($hour::int $minute::int $second::int) ...]
```

Raises `CXER3300 E_TIME_INVALID_COMPONENT` on out-of-range components.

### §3.3. Decomposition

```
[?def year            scope=public pure [returns int]  ($d::any) ...]
[?def month           scope=public pure [returns int]  ($d::any) ...]
[?def day             scope=public pure [returns int]  ($d::any) ...]
[?def hour            scope=public pure [returns int]  ($t::any) ...]
[?def minute          scope=public pure [returns int]  ($t::any) ...]
[?def second          scope=public pure [returns int]  ($t::any) ...]
[?def nanosecond      scope=public pure [returns int]  ($t::any) ...]
[?def weekday         scope=public pure [returns atom] ($d::any) ...]
[?def day-of-year     scope=public pure [returns int]  ($d::any) ...]
[?def week-of-year    scope=public pure [returns int]  ($d::any) ...]
[?def timezone-offset scope=public pure [returns int]  ($dt::datetime) ...]
[?def to-unix         scope=public pure [returns int]  ($dt::datetime) ...]
[?def to-unix-ms      scope=public pure [returns int]  ($dt::datetime) ...]
[?def to-unix-ns      scope=public pure [returns int]  ($dt::datetime) ...]
[?def time-of         scope=public pure [returns time] ($dt::any) ...]
```

`hour` / `minute` / `second` / `nanosecond` read a datetime's clock or a time's (§2.3). `time-of` answers a datetime's wall clock as written, in its own offset (`[$time:time-of 2026-05-26T14:30:45.5+02:00]` is `14:30:45.5`); a time answers itself.

`weekday` returns one of `:monday`, `:tuesday`, …, `:sunday`. `timezone-offset` returns seconds from UTC.

`to-unix`, `to-unix-ms` and `to-unix-ns` count the instant's seconds, milliseconds and nanoseconds since 1970-01-01T00:00:00Z, truncated toward zero. Seconds and milliseconds are exact over the whole datetime range (years 0001–9999); the nanosecond count fits an `int` only from about 1677-09-21 to 2262-04-11, and outside that range `to-unix-ns` refuses `CXER3304` rather than wrap. `to-utc` is exact over the whole range (cx-private#1875 §17; case time-gap-343).

### §3.4. Arithmetic

```
[?def add               scope=public pure [returns any]      ($t::any $d::duration) ...]
[?def subtract          scope=public pure [returns any]      ($t::any $d::duration) ...]
[?def diff              scope=public pure [returns duration] ($a::any $b::any) ...]
[?def add-days          scope=public pure [returns any]      ($d::any $n::int) ...]
[?def add-months        scope=public pure [returns any]      ($d::any $n::int) ...]
[?def add-months-strict scope=public pure [returns any]      ($d::any $n::int) ...]
[?def add-years         scope=public pure [returns any]      ($d::any $n::int) ...]
[?def add-hours         scope=public pure [returns datetime] ($dt::datetime $n::int) ...]
[?def add-minutes       scope=public pure [returns datetime] ($dt::datetime $n::int) ...]
[?def add-seconds       scope=public pure [returns datetime] ($dt::datetime $n::int) ...]
```

`add` / `subtract` / `add-hours` / `add-minutes` / `add-seconds` are Duration operations (§2.1). `add` / `subtract` on a date with a duration that is a whole number of days answer a date; with a duration that has a sub-day part they answer a datetime — the date's midnight UTC plus the duration, `[$time:add 2011-04-25 [$time:duration-h 1]]` is `2011-04-25T01:00:00Z` — never the date with the part silently dropped (GAPS-1; case time-200, time-201, gap-121). `add-days` / `add-months` / `add-years` are Period operations: on a date they answer a date; on a datetime they answer a datetime with the same time of day and offset on the later calendar unit (§2.1) — `[$time:add-days [$time:parse-datetime '2012-02-13T09:30:00Z'] 1]` is `2012-02-14T09:30:00Z`, never the bare date (GAPS-1; case time-202, time-203, gap-122). `add-months` clamps to end-of-month (e.g. Jan 31 + 1 month → Feb 28); `add-months-strict` raises `CXER3300` instead. `diff($a $b)` returns the duration from `$b` to `$a` — the duration scalar, rendered as a literal is (`time-029`, `time-039`, `time-189`, `time-190`) (RULED: TDUR-1).

### §3.5. Duration construction and conversion

```
[?def duration-ms       scope=public pure [returns duration] ($ms::int) ...]
[?def duration-s        scope=public pure [returns duration] ($s::int) ...]
[?def duration-m        scope=public pure [returns duration] ($m::int) ...]
[?def duration-h        scope=public pure [returns duration] ($h::int) ...]
[?def duration-d        scope=public pure [returns duration] ($d::int) ...]
[?def duration-parts    scope=public pure [returns element]  ($d::duration) ...]
[?def duration-total-ms scope=public pure [returns int]      ($d::duration) ...]
[?def duration-total-s  scope=public pure [returns int]      ($d::duration) ...]
[?def duration-total-h  scope=public pure [returns float]    ($d::duration) ...]
[?def duration-add      scope=public pure [returns duration] ($a::duration $b::duration) ...]
[?def duration-sub      scope=public pure [returns duration] ($a::duration $b::duration) ...]
[?def duration-mul      scope=public pure [returns duration] ($d::duration $n::int) ...]
[?def duration-div      scope=public pure [returns duration] ($d::duration $n::int) ...]
```

`duration-parts` returns `[duration-parts days=1 hours=2 minutes=30 seconds=45 nanoseconds=0]`.

The `[returns duration]` constructors and operations here (`duration-add` / `-sub` / `-mul` / `-div`: `time-049`…`time-052`, `time-189`, `time-190`), `diff` (§3.4) and `parse-duration` (§3.6) answer the duration scalar a `1s` / `100ms` literal carries, rendered as that literal is (`time-040`…`time-044`, `time-059`…`time-061`, `time-178`), so a DURATION slot takes the answer (`time-176`, `time-177`) and every `$d::duration` operation reads it, as it reads a literal or an int nanosecond count (`time-179`…`time-185`; a non-duration refused, `time-186`) (RULED: TDUR-1).

### §3.6. Parsing

```
[?def parse-date        scope=public pure [returns date]     ($s::string) ...]
[?def parse-datetime    scope=public pure [returns datetime] ($s::string) ...]
[?def parse-instant     scope=public pure [returns instant]  ($s::string) ...]
[?def parse-time        scope=public pure [returns time]     ($s::string) ...]
[?def parse-duration    scope=public pure [returns duration] ($s::string) ...]
[?def parse-rfc3339     scope=public pure [returns datetime] ($s::string) ...]
[?def parse-rfc2822     scope=public pure [returns datetime] ($s::string) ...]
[?def parse-with-format scope=public pure [returns datetime] ($s::string $format::string) ...]
[?def parse-strftime    scope=public pure [returns datetime] ($s::string $format::string) ...]
```

- `parse-date` / `parse-datetime` — ISO 8601. A string with no zone parses to a zoneless datetime (§2.2). `parse-datetime` also reads a date-only ISO 8601 string as that date's **zoneless** midnight — no zone written, no zone read, the one rule for every zoneless input: `[$time:parse-datetime '2011-04-25']` is `2011-04-25T00:00:00`, as `'2011-04-25T00:00:00'` reads (Python's `fromisoformat`); its instant is that midnight read as UTC (RULED: STREAM-1, cx-private#1843 §20; case time-gap-319-date-only-stays-zoneless; formerly the UTC midnight, GAPS-1 gap-120). `[cast $d :datetime]` of a date value stays its midnight UTC (code.md §6.5 P6).
- `parse-instant` — ISO 8601 normalized to UTC; a date-only string is its midnight UTC, as for `parse-datetime` (GAPS-1; case time-198, gap-120).
- `parse-time` — an ISO 8601 extended time of day, `HH:MM:SS[.fff]` (00-23:00-59:00-59, no zone), to the `time` kind's canonical image (`'23:59:59.000'` is `23:59:59`); anything else is `CXER3301` (§2.3).
- `parse-duration` — ISO 8601 duration (`"PT1H30M"`) or shorthand (`"1h30m"`, `"100ms"`). The ISO form runs `P[nW]` alone or `P[nD][T[nH][nM][nS]]`, each designator once and in order (a zero part may be absent: `PT1H2S`), a fraction on the seconds only, a leading `-` for a negative duration, no surrounding whitespace; years and months are calendar units, not exact time (§2.1), and are refused by name — `add-years` / `add-months` read them (cx-core-code#128; RULED: STREAM-1).
- `parse-rfc3339` / `parse-rfc2822` — strict variants for those formats. `parse-rfc3339` reads RFC 3339 §5.6 `date-time` only: two-digit month and day, seconds present, an offset `Z` or `±HH:MM` (hour ≤ 23, minute ≤ 59), a leap second only at 23:59 UTC (cx-core-code#128).
- `parse-date` reads an ISO 8601 calendar date `YYYY-MM-DD`: four year digits, two each for month and day; a leading `-` only as cx's own image of a year before 1 (cx-core-code#128).
- `parse-with-format` — pattern-driven parse using ICU/LDML symbols (§3.7), at the root locale.
- `parse-strftime` — parse-only escape hatch for ingesting strings produced by external strftime-based tools (C/Python `%Y-%m-%d %H:%M:%S` tokens). No strftime emission counterpart; CXDM emits LDML exclusively.

Raises `CXER3301 E_TIME_PARSE_MALFORMED` with byte offset on failure.

### §3.7. Formatting

```
[?def format-iso8601     scope=public pure [returns string] ($dt::any) ...]
[?def format-rfc3339     scope=public pure [returns string] ($dt::datetime) ...]
[?def format-rfc2822     scope=public pure [returns string] ($dt::datetime) ...]
[?def format-with-format scope=public pure [returns string] ($dt::any $format::string) ...]
[?def format-duration    scope=public pure [returns string] ($d::duration) ...]
[?def format-relative    scope=public pure [returns string] ($dt::datetime $now-dt::datetime) ...]
```

`format-with-format` accepts ICU/LDML pattern symbols (same language as [`cx-stdlib/locale`](locale.md) §3.3) rendered at the root locale:

- `yyyy` 4-digit year, `yy` 2-digit
- `MM` zero-padded month number, `MMM` short month name, `MMMM` full month name (root-locale English here; locale-aware via `locale/format-date`)
- `dd` zero-padded day, `d` non-padded
- `HH` 24-hour, `hh` 12-hour, `a` AM/PM
- `EEEE` full weekday name, `EEE` short
- `mm` minute, `ss` second, `SSS` millisecond
- `z` time zone name, `Z` offset

### §3.8. Timezone

```
[?def timezone         scope=public pure   [returns element]         ($name::string) ...]
[?def to-timezone      scope=public pure   [returns datetime]        ($dt::datetime $tz::string) ...]
[?def to-utc           scope=public pure   [returns datetime]        ($dt::datetime) ...]
[?def system-timezone  scope=public impure [returns string]          () ...]
[?def list-timezones   scope=public pure   [returns [sequence string]] () ...]
```

Timezone names are IANA tz database identifiers (`"America/New_York"`). The tz database is resolved at runtime in order:

1. `CX_TZ_DIR` environment variable (zoneinfo-layout directory) — explicit override.
2. System tz database (`/usr/share/zoneinfo` on Unix-like systems, or the directory `CX_TZ_SYSTEM_DIR` names; set and empty, no system database is read) — if present.
3. Bundled snapshot — fallback compiled into the binary: the tz database itself, every zone with its transitions, so a host with no tz database answers as one with it (cx-core-code#243).

A zone read from a database is its TZif data (RFC 8536): every recorded transition with its offset, and past the last one the file's POSIX TZ rule — a past instant takes the rule of its year, not today's. `list-timezones` answers the zones of the database in use, the bundled snapshot's when none is readable (cx-core-code#129; RULED: STREAM-1).

Raises `CXER3302 E_TIME_UNKNOWN_TIMEZONE` for unrecognized identifiers.

### §3.9. Predicates

```
[?def is-leap-year  scope=public pure [returns bool] ($year::int) ...]
[?def is-before     scope=public pure [returns bool] ($a::any $b::any) ...]
[?def is-after      scope=public pure [returns bool] ($a::any $b::any) ...]
[?def is-same       scope=public pure [returns bool] ($a::any $b::any) ...]
[?def is-same-day   scope=public pure [returns bool] ($a::datetime $b::datetime) ...]
[?def days-in-month scope=public pure [returns int]  ($year::int $month::int) ...]
```

### §3.10. Recurrence rules — RFC 5545 RRULE + cron

A **`[recurrence]`** is a pure, homoiconic VALUE describing a repeating schedule (the RRULE-grade rule type); expansion reads **no clock** (the anchor and query instants are passed in), so it is referentially transparent and fixture-reproducible. The consumer that *acts* on a schedule is `cx-stdlib/sched` (XAP); this surface only computes *when*.

```cx
[recurrence
  freq=:weekly                      # SECONDLY|MINUTELY|HOURLY|DAILY|WEEKLY|MONTHLY|YEARLY (atom)
  interval=1                        # positive int; default 1
  anchor="2026-06-01T09:00:00"      # wall-clock seed (ISO-8601 local datetime, §3.6)
  tz="America/New_York"             # IANA tz (§3.8); anchor + BYHOUR/MINUTE/SECOND are LOCAL to it
  wkst=:monday                      # week-start atom; default :monday (RFC 5545 MO)
  count=10                          # bound — at most 10 fires (mutually exclusive with until)
  [by-second 0] [by-minute 0 30] [by-hour 9 17]
  [by-day :tuesday [nth -1 :friday]]   # weekday atoms, or [nth N :weekday] ordinal pairs (MONTHLY/YEARLY only)
  [by-month-day 1 15 -1] [by-year-day 1 -1] [by-week-no 1 -1] [by-month 1 6 12]
  [by-set-pos 1 -1]]                # pick the i-th / i-th-from-last candidate of each interval
```

Field semantics mirror RFC 5545 §3.3.10: `freq`+`interval` set the base interval; `BY*` parts coarser-than-or-equal-to `freq` **filter**, finer parts **expand**, in the RFC's fixed evaluation order; `BYSETPOS` selects from the fully-expanded sorted candidate set of one interval. `anchor`/`until` are **wall-clock local in `tz`** so a rule round-trips through DST without drift (§4.2, gap→forward/overlap→earlier adopted verbatim). With neither `count` nor `until` the rule is infinite. `[recurrence]` is a new tag, not a handle (no `on-close`).

```
[?def recurrence       scope=public pure [returns element]            ($freq::atom $anchor::datetime $tz::string $opts::map {}) ...]
[?def validate-rule    scope=public pure [returns element]            ($rule::element) ...]
[?def is-valid-rule    scope=public pure [returns bool]               ($rule::element) ...]
[?def parse-rrule      scope=public pure [returns element]            ($s::string $anchor::datetime $tz::string $opts::map {}) ...]
[?def format-rrule     scope=public pure [returns string]             ($rule::element) ...]
[?def parse-cron       scope=public pure [returns element]            ($s::string $tz::string $opts::map {}) ...]
[?def format-cron      scope=public pure [returns element]            ($rule::element) ...]
[?def next-occurrence  scope=public pure [returns datetime]           ($rule::element $after::datetime) ...]
[?def occurrences-in   scope=public pure [returns [sequence datetime]] ($rule::element $from::datetime $to::datetime) ...]
[?def nth-occurrence   scope=public pure [returns datetime]           ($rule::element $n::int) ...]
[?def rule-freq        scope=public pure [returns atom]               ($rule::element) ...]
[?def rule-bound       scope=public pure [returns element]            ($rule::element) ...]
[?def rule-is-finite   scope=public pure [returns bool]               ($rule::element) ...]
```

- **Construction/validation** — `recurrence` builds + **validates eagerly** (a malformed field → `CXER3322`; a contradictory combination → `CXER3323`); `validate-rule` runs the full check on a hand-written `[recurrence]` literal and **raises** on a fault (a malformed rule is a genuine fault, not a value); `is-valid-rule` is the total never-raising predicate.
- **Surface parse/format** — `parse-rrule` (RFC 5545 `RRULE`; anchor + `tz` explicit; `BYDAY=3TH`→`[nth 3 :thursday]`; malformed → `CXER3320`); `format-rrule` is **total** (every rule has an RRULE form). `parse-cron` (5/6-field or `@macro`; malformed → `CXER3321`); `format-cron` **raises `CXER3324`** for a rule cron cannot express (`INTERVAL>1`, `BYSETPOS`, ordinal `BYDAY`, etc.) rather than fabricate a lossy result.
- **Expansion** (the sched-facing surface) — `next-occurrence` (first occurrence **strictly after** `$after`, DST-resolved; past a bounded rule's last → **absence**, not `null`/error, SAP §1); `occurrences-in` (half-open `[from,to)`, ascending; empty window → empty sequence); `nth-occurrence` (1-based from anchor; `$n<1` → `CXER3326`; beyond a bounded last → absence). An (near-)infinite expansion is bounded by a `max-occurrences` guard → `CXER3325`, never a hang.
- **Introspection** — `rule-freq`, `rule-bound` (`[count N]`/`[until $dt]`/absence), `rule-is-finite`.

The `$opts` key set of `recurrence` is closed — `interval`, `wkst`, `count`, `until` and the `by-*` parts above (`freq`, `anchor`, `tz` are positional) — and `parse-rrule` / `parse-cron` define no option key at all: a key outside the verb's set is refused by name with `cx-err:CXER0100` (README §4.1; cx-private#1812, case `time-198`; RULED: GAPS-1).

All recurrence functions are **pure** (no clock, no host) — the only impurity in a recurrence-driven schedule is the caller's own `[$time:now]` anchor and the `sched` arm, neither of which lives here.

### §3.11. Business calendars — open-time arithmetic

A **`[business-calendar]`** is a pure, homoiconic VALUE naming when a business is open (RULED: WF-24 — the calendar value and its arithmetic land here, beside §3.10's clock-free recurrence surface; [`platform/flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.22's `calendar=` measures its durations against one). Its two functions read **no clock** — the instant is an argument — so, like §3.10, they are referentially transparent and fixture-reproducible.

```cx
[business-calendar tz="America/New_York"            # IANA tz (§3.8), REQUIRED; every row is wall-clock LOCAL to it
  [hours day=:monday from="09:00" to="17:00"]      # a weekday atom (:monday … :sunday); half-open [from, to)
  [hours day=:friday from="09:00" to="12:00"]      # several rows on one day are split hours
  [hours day=:friday from="13:00" to="17:00"]      # HH:MM or HH:MM:SS; to="24:00" is the end of the local day
  [holiday date=2026-12-25]                        # closes its whole local day
  [closure from="2026-12-24T12:00:00" to="2026-12-24T17:00:00"]]   # closes a half-open local interval
```

The shape is **closed**: `tz=` is the calendar's only attribute; its content is `[hours]`, `[holiday]` and `[closure]` rows (comments aside), each attributes-only. An `[hours]` row's `from=` precedes its `to=` inside one local day; a `[closure]` bound is a local datetime (or a date, meaning its midnight) carrying **no** offset — one reading per bound. Local times resolve to instants through §4.2's DST rule (gap → forward, overlap → earlier), and open time is measured in **real elapsed time** between those instants, so an open interval spanning a spring-forward gap is an hour shorter than its labels. Every closed or open instant has **one** declaring row: overlapping closures, overlapping `[hours]` rows on one day and a repeated holiday date are contradictions. A calendar with **no `[hours]` row is never open**, so it is refused (`CXER3307`), not answered with absence: both questions below would search forever. Holidays and closures are finite, so a calendar with an `[hours]` row always has a next open instant.

```
[?def add-open-duration scope=public pure [returns datetime] ($cal::element $t::datetime $d::duration) ...]
[?def next-open-instant scope=public pure [returns datetime] ($cal::element $t::datetime) ...]
```

- **`add-open-duration`** answers the **earliest** instant at which `$d` of the calendar's open time has elapsed since `$t`: 4h armed at 15:00 Friday under 09:00–17:00 Mon–Fri is 11:00 Monday; 2h from 15:00 Friday is 17:00 Friday (the interval's end, not Monday's opening); a zero duration is `$t` itself, open or not. `$d` is a duration (int nanoseconds, §3.5, or a duration literal); a negative one refuses `CXER3308`.
- **`next-open-instant`** answers the first instant **at or after** `$t` at which the calendar is open — `$t` itself when it is inside open hours (unlike `next-occurrence`'s strict *after*: an instant already open is where open time starts counting).
- `$t` is an absolute instant (a datetime's offset is honored; none is UTC). The answer is a datetime rendered in the calendar's `tz=` at that instant's offset. A malformed calendar refuses `CXER3306`, a contradictory one `CXER3307`, an unknown `tz=` `CXER3302`, and an answer past the instant range `CXER3304` — each a genuine fault of the value, never a silent default.

## §4. Edge cases and policy

### §4.1. Calendar ambiguity

Period operations on `add-months` / `add-years` clamp toward end-of-month when the source day-of-month does not exist in the destination month. `add-months-strict` raises `CXER3300` instead.

### §4.2. Daylight Saving

Duration operations (`add` with a `duration`, `add-hours` / `add-minutes` / `add-seconds`) add real elapsed seconds; the local wall-clock representation shifts across DST. Period operations (`add-days` / `add-months` / `add-years`) keep the same wall-clock time on the later calendar unit; gap times roll forward to the next valid local time, overlap times resolve to the earlier offset.

### §4.3. Leap seconds

Not represented. CXDM models UTC without leap-second adjustment, matching Python `datetime`, Java `java.time`, Go `time`, and JavaScript `Date`/`Temporal`. TAI / GPS time are out of scope.

### §4.4. Precision

Datetime stores nanoseconds internally; sub-nanosecond input truncates. Actual clock precision is OS-dependent.

### §4.5. Format string compatibility

`format-with-format` and `parse-with-format` use ICU/LDML patterns, the same pattern language as [`cx-stdlib/locale`](locale.md) §3.3. CXDM emits LDML only; strftime is a parse-only escape hatch (§3.6).

### §4.6. Mock clock semantics

A `$mock`-scoped clock is frozen: reads return the same pinned instant until `mock-advance` or `mock-set` moves it. `now-mock` / `today-mock` / `instant-now-mock` establish the initial pin; `mock-advance($d)` steps it; `mock-set($t)` re-pins.

## §5. Error codes

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER3300` | `E_TIME_INVALID_COMPONENT` | Construction with out-of-range component; `add-months-strict` on non-existent target day; `days-in-month` with an out-of-range month or component |
| `CXER3301` | `E_TIME_PARSE_MALFORMED` | Parse failure with byte offset |
| `CXER3302` | `E_TIME_UNKNOWN_TIMEZONE` | Unknown IANA tz identifier |
| `CXER3303` | `E_TIME_FORMAT_TOKEN_UNKNOWN` | Unknown token in LDML pattern or strftime token |
| `CXER3304` | `E_TIME_DURATION_OVERFLOW` | Duration arithmetic exceeds nanosecond representation range |
| `CXER3305` | `E_TIME_DURATION_DIV_ZERO` | `duration-div` (or any duration numeric division/modulo) by zero (`time-053`, `time-191`; RULED: DIVZ-1) |
| `CXER3306` | `E_TIME_CALENDAR_MALFORMED` | a `[business-calendar]` departing its closed shape (§3.11): another head, a missing `tz=`, an unknown attribute or row, an `[hours]` row with an unknown `day=` atom, a missing or malformed `from=`/`to=` or `from=` not before `to=`, a `[holiday]` date that is not a date, a `[closure]` bound carrying an offset or not ending after it starts |
| `CXER3307` | `E_TIME_CALENDAR_CONTRADICTORY` | a `[business-calendar]` with two readings of one instant (overlapping closures, overlapping `[hours]` rows on one day, a repeated holiday date) or none at all (no `[hours]` row — never open) |
| `CXER3308` | `E_TIME_CALENDAR_DURATION_NEGATIVE` | `add-open-duration` with a negative duration |
| `CXER3320` | `E_TIME_RRULE_MALFORMED` | `parse-rrule` on an unparseable RRULE string (byte offset) |
| `CXER3321` | `E_TIME_CRON_MALFORMED` | `parse-cron` on a wrong-field-count / malformed cron or unknown `@macro` |
| `CXER3322` | `E_TIME_RULE_FIELD_INVALID` | a `BY*` value out of range, a non-positive `interval`, an unknown `freq`/`wkst` atom, or an ordinal `BYDAY` under a freq < `MONTHLY` |
| `CXER3323` | `E_TIME_RULE_CONTRADICTORY` | a rule that can never produce an occurrence (`BYMONTH=2`+`BYMONTHDAY=30`, both `count` and `until`, etc.) |
| `CXER3324` | `E_TIME_CRON_INEXPRESSIBLE` | `format-cron` on a rule cron cannot express (`INTERVAL>1`, `BYSETPOS`, ordinal `BYDAY`, `COUNT`/`UNTIL`, …) |
| `CXER3325` | `E_TIME_OCCURRENCE_LIMIT` | expansion of an (near-)infinite rule exceeded the `max-occurrences` search budget (guard, never a hang) |
| `CXER3326` | `E_TIME_OCCURRENCE_INDEX` | `nth-occurrence` with `$n < 1` |

`CXER3309–CXER3319` are reserved for future non-recurrence `time` growth; `CXER3327–CXER3349` are reserved for future recurrence extensions (`RDATE`/`EXDATE`, non-Gregorian calendars, an optional per-rule `dst=` override). Empty/exhausted expansion is **absence**, not a code (§3.10).

## §6. Conformance fixtures

Under `conformance/stdlib/time.cxd`:

- ISO 8601 round-trip: parse → format produces canonical form.
- RFC 3339 and RFC 2822 round-trip.
- Duration shorthand: `"1h30m"`, `"100ms"`, `"P1DT2H"` parse to expected nanoseconds.
- Component decomposition returns expected ints.
- Calendar arithmetic: `add-months` clamps Jan 31 + 1 month to Feb 28; `add-months-strict` raises `CXER3300`.
- Duration vs Period: `add-hours` across spring-forward is exactly 3600s later with local rendering shifted; `add-days` keeps the same wall-clock time on the next calendar day.
- Timezone conversion: UTC → `America/New_York` returns expected offset.
- Timezone resolution: `CX_TZ_DIR` honored; bundled snapshot serves when no system zoneinfo is present.
- DST: adding hours across spring-forward / fall-back produces correct UTC.
- Mock now: two reads without advancing return the same instant; `mock-advance` steps it; `mock-set` re-pins.
- Leap year: 2024 true, 2025 false, 2100 false.
- Days in month: 29 in Feb 2024, 28 in Feb 2025.
- LDML format: `yyyy-MM-dd HH:mm:ss` produces canonical form.
- `parse-strftime` ingests `%Y-%m-%d %H:%M:%S`.
- **Recurrence — RRULE round-trip**: `parse-rrule → format-rrule` is identity for RFC 5545-grade rules; `BYDAY=3TH` ↔ `[nth 3 :thursday]`; a malformed RRULE raises `CXER3320`.
- **Recurrence — cron round-trip**: 5/6-field + `@macro` parse; `format-cron` round-trips a cron-expressible rule and raises `CXER3324` for one it cannot express (`INTERVAL=2`, `BYSETPOS`, …).
- **Recurrence — expansion**: `occurrences-in` over a window matches the RFC 5545 reference set (incl. `BYSETPOS=-1` "last weekday of month", DST-spanning weekly rule keeps 09:00 local); `next-occurrence` is exclusive of `$after`; a bounded rule's post-last query and an empty window are **absence**/empty sequence (not error); `nth-occurrence $n<1` raises `CXER3326`; a contradictory rule raises `CXER3323` at construction.
- **Recurrence — purity**: identical `(rule, anchor, query)` always yields the identical occurrence set (no clock read).
- **Business calendar — open-time arithmetic** (`time-159`…`time-174`): 4h armed 15:00 Friday under 09:00–17:00 Mon–Fri is 11:00 Monday, and a holiday or a closure on the Monday moves it; the earliest-instant boundary (2h → 17:00 Friday) and a zero duration; `next-open-instant` inclusive inside open hours and the next opening outside them; DST inside the calendar's tz (fall-back and spring-forward weekends, an interval spanning the gap); split hours and `to="24:00"`; a year-long closure; the zero-open-hours calendar refuses `CXER3307`; the malformed shapes `CXER3306`; overlaps and a repeated holiday `CXER3307`; an unknown tz `CXER3302`; a negative duration `CXER3308`; identical `(calendar, instant)` always answers the identical instant.

## §7. Open follow-ups

- Lunar / Hijri / Hebrew calendars.
- Sub-microsecond clock (representation supports nanos; OS precision varies).
- Combined `add-period($dt "P1M2D")` for mixed months+days in one call.
- `tz-database-version` introspection and a documented refresh cadence for the bundled snapshot.
- Ranges and intervals: `interval`, `is-within`, etc.

## §8. Capabilities

Effectful functions in `cx-stdlib/time` run under deny-by-default capabilities ([`spec/03-approved/core/security.md`](../core/security.md) §2): the effect point checks the active set and raises `cx-err:CXER0271` (E_CAP_DENIED, naming the missing capability and resource) when the grant is absent. Pure functions (in-memory transforms, parsing, formatting) require no capability.

Only the wall-clock and timezone reads consult the host. The mock controls (`mock-set`, `mock-advance`) and all duration/calendar arithmetic, parsing, and formatting are pure.

| Capability | Functions |
|---|---|
| `clock` | `now`, `utc-now`, `today`, `instant-now`, `monotonic-now`, `system-timezone` |
| (none) | `mock-set`, `mock-advance`, all duration/calendar arithmetic & formatting, the entire **recurrence** surface (§3.10 — pure, no clock), and the **business-calendar** surface (§3.11 — pure, no clock) |

The `clock` row is also the module's whole **`time` pack**, the one part of `cx-stdlib/time` an `embed` build leaves out (its six calls there answer `CXER0136`, the profile gate's `time` probe); every other function, the `(none)` row, is composed into every build that evaluates — `embed`, `cli` and `platform` — so `[$time:parse-duration '30s']` answers the duration `30s` at each (`time-175`; RULED: TDUR-1) and a pure consumer reading a declaration's quoted duration answers alike at each (`connector-1252`) (RULED: TIMEP-1).

## §9. Cross-references

- [`spec/03-approved/stdlib/locale.md`](locale.md) — locale-aware date/time formatting.
- [`spec/03-approved/core/cxdm.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/cxdm.md) — date / datetime / instant / duration scalar kinds.
- Recurrence (§3.10): RFC 5545 §3.3.10 (RRULE) + §3.8.5 (recurrence rule property); cron 5/6-field convention. The acting consumer is `cx-stdlib/sched` (XAP) — this surface computes occurrence instants; sched arms timers on them.
- Business calendars (§3.11): the acting consumer is `cx-platform/flow`'s `calendar=` ([`platform/flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.22, RULED: WF-24) — this surface computes the instant a calendar-open duration ends; flow records it at activation.
- [`spec/03-approved/core/code.md`](../core/code.md) — `[?sleep]` directive.
- IANA tz database, RFC 3339, RFC 2822, ISO 8601, ICU/LDML — external normative references.
