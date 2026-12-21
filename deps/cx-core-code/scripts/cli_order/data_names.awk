# data_names.awk — https://github.com/cx-home/cx-private/issues/2052: awk -f data_names.awk NM TOUCHED — the globals of a
# built program at the addresses scripts/cli_order/data_trace.c noted (TOUCHED: 16 hex digits a line, first touch
# first), one Mach-O symbol a line, first touch first: ld64's -order_file input. NM is `nm -n` of the program (its
# symbols kept). A global is listed when it is a data symbol of at most 8,192 bytes (to the next symbol): the
# collector's heap table, its chunk lists and the pools' tallies are touched a page of many, and stay where they are.
function num(h,    i, v) {
	v = 0
	for (i = 1; i <= length(h); i++) v = v * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1
	return v
}
NR == FNR {
	if (NF == 3 && length($1) == 16) { n++; addr[n] = $1; typ[n] = $2; nam[n] = $3 }
	next
}
length($1) == 16 {
	lo = 1; hi = n
	if (n == 0 || $1 < addr[1]) next
	while (lo < hi) { mid = int((lo + hi + 1) / 2); if (addr[mid] <= $1) lo = mid; else hi = mid - 1 }
	if (lo >= n || typ[lo] !~ /^[dDbBsScC]$/ || nam[lo] !~ /^_/ || seen[nam[lo]]++) next
	if (num(addr[lo + 1]) - num(addr[lo]) > 8192) next
	print nam[lo]
}
