# Operator decision 2026-11-21 14:33 ET — one run accepted for a row over about 10 hours

**Status: RULED (operator, 2026-11-21 14:33 ET, to the dispatcher's ask on https://github.com/cx-home/cx-private/issues/2033). RUNS-2033.**

## The operator's words, verbatim

"b) but add an issue to the backlog to continue improving performance" — to the ask "(b) Accept one run for
rows that take more than about 10 hours, shown on the card as \"1 run\"".

## RUNS-2033 — a report-card row whose single run takes more than 10 hours is accepted with one run, shown as '1 run'

A measured row carries runs= as an odd count of rounds and the middle one ('3 middle', '5 middle', ...).
A row whose single run takes more than 10 hours, stated as run-hours= on the row or its match, is accepted
with runs="1"; the card prints '1 run' beside its value. A runs="1" row without run-hours=, or with 10 hours
or less, is refused as before. `make close-check` applies the same rule as `make report-card-check`.
First use: cx-private#2033's 10,000,000-entry ownership move (box-p-p2m2t, about 13.7 h). The follow-up to
keep improving the move's performance is https://github.com/cx-home/cx-private/issues/2083.
