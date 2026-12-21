@[has_globals]
module code

import cx

// builtin_min_args.v — the fewest arguments a builtin's native reads
// (https://github.com/cx-home/cx-core-code/issues/415).
//
// A native's arm reads its arguments by position (`s_arg_str(args[1]) or {
// return none }`), so a call with fewer arguments than the arm reads indexed
// args[] past its end: a V panic (`array.get: index out of range`) ended the
// whole process, where a wrong call must answer an err the program can catch.
// The check is ONE place, dispatch_call_fallback (eval.v): a call with fewer
// arguments than builtin_min_args(name) answers CXER0100
// '<name>: expected at least <n> argument(s), got <m>' before any stage is
// asked. The floor is read once per name, with its route (builtin_route.v), so a
// correct call pays one integer compare.
//
// THE TABLE holds every name whose native indexed past a short args[] on core
// main d2a6fd906 (a call with no arguments, then one argument of each kind and
// one too few, swept over every hyphenated name in vcx/code). Each count is the
// larger of (a) one more than the most arguments a call was seen to index past
// and (b) the fewest arguments any call in the stdlib, fixtures, tests and docs
// passes, read against the arm where those differ — never more than the fewest
// a stdlib wrapper passes (tests/builtin_min_args_sweep_test.v holds that, and
// sweeps every name again, so a new native that indexes a short args[] fails it).
//
// A ring-2 pack outside this repository declares its own floors with
// ring2_min_args_register at registration (its names are not this table's).

__global (
	// name -> floor, written by ring2_min_args_register at init (before the
	// first call, as the pack registries are), read when a route is computed
	g_ring2_min_args map[string]int
)

// ring2_min_args_register declares the fewest arguments each named native of a
// ring-2 pack reads; dispatch_call_fallback answers a call with fewer CXER0100
// instead of entering the pack. Call it at registration, beside
// ring2_builtin_register. A later declaration of a name replaces the earlier.
pub fn ring2_min_args_register(floors map[string]int) {
	for name, n in floors {
		g_ring2_min_args[name] = n
	}
	builtin_route_clear()
}

// builtin_too_few_args is the err a call with fewer arguments than its native
// reads answers (CXER0100, the #536 lane's code and wording)
fn builtin_too_few_args(name string, want int, got int) cx.Node {
	return mk_err('cx-err:CXER0100', '${name}: expected at least ${want} argument(s), got ${got}')
}

// builtin_min_args is NAME's floor: the fewest arguments its native reads, 0
// for a name with none (its arm checks its own count, or reads none)
fn builtin_min_args(name string) int {
	match name {
		'crypto-hmac-finalize', 'crypto-jwks-parse', 'csv-emit', 'csv-parse', 'email-attachments',
		'email-bcc-addrs', 'email-build', 'email-cc-addrs', 'email-date-header',
		'email-decode-encoded-word', 'email-emit', 'email-format-address',
		'email-format-address-list', 'email-from-addr', 'email-headers', 'email-html-body',
		'email-in-reply-to', 'email-is-bounce', 'email-is-hard-bounce', 'email-is-multipart',
		'email-list-unsubscribe', 'email-message-id', 'email-parse', 'email-parse-address',
		'email-parse-address-list', 'email-parse-dsn', 'email-parse-dsn-bytes', 'email-parts',
		'email-references', 'email-subject', 'email-text-body', 'email-to-addrs', 'env-exit',
		'env-remaining', 'env-usage', 'env-write-error-line', 'env-write-line', 'ft-doc-ids',
		'ft-index', 'ft-index-stats', 'ft-parse-query', 'ft-score-of', 'geo-bbox',
		'geo-bbox-center', 'geo-bbox-of', 'geo-bbox-of-polygon', 'geo-format-geojson',
		'geo-format-wkt', 'geo-is-valid-lat', 'geo-is-valid-lon', 'geo-normalize-bbox',
		'geo-normalize-lat', 'geo-normalize-lon', 'geo-normalize-point', 'geo-parse-geojson',
		'geo-parse-wkt', 'geo-polygon', 'geo-polygon-centroid', 'geo-polygon-is-closed',
		'geo-polygon-is-valid', 'hash-blake3', 'hash-blake3-hex', 'hash-blake3-string',
		'hash-format-base32', 'hash-format-base64-url', 'hash-format-hex', 'hash-hasher-finalize',
		'hash-hasher-new', 'hash-parse-base64-url', 'hash-parse-hex', 'hash-sha256',
		'hash-sha256-hex', 'hash-sha256-string', 'hash-sha384', 'hash-sha384-hex', 'hash-sha512',
		'hash-sha512-hex', 'hash-sri-parse', 'html-emit-bytes', 'html-extract-text', 'html-parse',
		'html-parse-bytes', 'html-parse-fragment', 'html-sanitize', 'html-sanitize-tree',
		'html-serialize', 'html-serialize-xhtml', 'http-body-bytes', 'http-body-bytes-wire',
		'http-body-text', 'http-has-body', 'http-headers', 'http-last-event-id', 'http-ok',
		'http-source-open', 'http-sse-state', 'http-status', 'http-ws-handshake', 'http-ws-open',
		'http-ws-state', 'http-ws-subprotocol', 'i18n-catalog-from-map', 'i18n-catalog-keys',
		'i18n-catalog-locales', 'i18n-catalog-merge-seq', 'io-close', 'io-created-time',
		'io-exists', 'io-flush', 'io-glob', 'io-glob-iter', 'io-is-directory', 'io-is-eof',
		'io-is-file', 'io-is-symlink', 'io-line-iter', 'io-list-dir', 'io-make-dir',
		'io-make-dirs', 'io-modified-time', 'io-read-all', 'io-read-all-bytes', 'io-read-file',
		'io-read-file-bytes', 'io-read-file-lines', 'io-read-line', 'io-readlink', 'io-remove',
		'io-remove-dir', 'io-remove-tree', 'io-size', 'io-stat', 'io-tell', 'io-temp-dir',
		'io-truncate', 'io-unlock', 'io-update-file', 'io-walk', 'io-watch', 'io-watch-close',
		'io-watch-next', 'io-write-string', 'json-emit', 'json-emit-bytes', 'json-emit-pretty',
		'json-emit-stream', 'json-is-valid', 'json-parse', 'json-parse-bytes', 'json-parse-many',
		'json-parse-stream', 'locale-country-of', 'locale-is-supported', 'locale-language-of',
		'locale-script-of', 'locale-text-direction', 'math-acos', 'math-acosh', 'math-asin',
		'math-asinh', 'math-atan', 'math-atanh', 'math-bit-not', 'math-cos', 'math-cosh',
		'math-deg-to-rad', 'math-factorial', 'math-is-finite', 'math-is-infinite',
		'math-is-integer', 'math-is-nan', 'math-is-negative', 'math-is-positive', 'math-is-prime',
		'math-is-zero', 'math-leading-zeros', 'math-mean', 'math-median', 'math-mode',
		'math-multimode', 'math-popcount', 'math-product', 'math-rad-to-deg', 'math-round',
		'math-round-half-up', 'math-sign', 'math-sin', 'math-sinh', 'math-stddev',
		'math-stddev-pop', 'math-sum', 'math-tan', 'math-tanh', 'math-trailing-zeros',
		'math-truncate', 'math-variance', 'math-variance-pop', 'mime-all-extensions-for-type',
		'mime-charset-of', 'mime-disposition-filename', 'mime-extension-for-type',
		'mime-format-content-disposition', 'mime-format-content-type', 'mime-is-application-type',
		'mime-is-audio-type', 'mime-is-binary-type', 'mime-is-image-type', 'mime-is-message-type',
		'mime-is-multipart-type', 'mime-is-structured-syntax', 'mime-is-text-type',
		'mime-is-valid-boundary', 'mime-is-video-type', 'mime-parse-accept',
		'mime-parse-content-disposition', 'mime-parse-content-type', 'mime-type-for-extension',
		'openpgp-dearmor', 'openpgp-keys', 'path-absolute', 'path-basename', 'path-canonical',
		'path-dirname', 'path-extension', 'path-has-extension', 'path-is-absolute',
		'path-is-posix-style', 'path-is-relative', 'path-is-windows-style', 'path-join-seq',
		'path-normalize', 'path-parent', 'path-parts', 'path-stem', 'process-close',
		'process-kill', 'process-pid', 'process-pipeline', 'process-poll', 'process-pty',
		'process-rss', 'process-run', 'process-spawn', 'process-spawn-pty', 'process-stderr',
		'process-stdin', 'process-stdout', 'process-terminate', 'process-usage', 'process-wait',
		'process-window-size', 'random-choose', 'random-crypto-base64-url', 'random-crypto-bytes',
		'random-crypto-hex', 'random-exponential', 'random-free', 'random-from-seed',
		'random-gen-bool', 'random-gen-float', 'random-gen-int', 'random-new',
		'random-next-bool-with', 'random-next-float-with', 'random-next-floats',
		'random-next-int-with', 'random-next-ints', 'random-poisson', 'random-seed',
		'random-shuffle', 're-compile', 're-escape', 're-group-count', 're-group-names',
		're-groups-all', 're-groups-map', 're-pattern-flags', 're-pattern-text', 'str-capitalize',
		'str-case-fold', 'str-code-point', 'str-escape-html', 'str-escape-json',
		'str-escape-regex', 'str-escape-shell', 'str-from-code-point', 'str-graphemes',
		'str-is-alpha', 'str-is-alphanumeric', 'str-is-ascii', 'str-is-blank', 'str-is-digit',
		'str-is-empty', 'str-is-lower', 'str-is-upper', 'str-is-whitespace', 'str-length',
		'str-length-bytes', 'str-lower', 'str-lower-locale', 'str-reverse', 'str-split-lines',
		'str-split-whitespace', 'str-swap-case', 'str-title', 'str-to-float', 'str-to-int',
		'str-to-number', 'str-trim', 'str-trim-end', 'str-trim-start', 'str-unescape-html',
		'str-upper', 'str-upper-locale', 'table-drop-missing', 'table-print', 'table-render',
		'url-build', 'url-build-raw', 'url-decode', 'url-emit-bytes', 'url-encode',
		'url-is-absolute', 'url-normalize', 'url-parse', 'url-parse-bytes', 'url-parse-lenient',
		'url-parse-whatwg', 'url-query-encode', 'url-query-parse', 'uuid-format', 'uuid-parse',
		'uuid-validate', 'uuid-variant', 'uuid-version' {
			return 1
		}
		'crypto-blake3-keyed', 'crypto-claim', 'crypto-ecdsa-sign', 'crypto-ed25519-sign',
		'crypto-hkdf-extract', 'crypto-hkdf-extract-sha512', 'crypto-hmac-new',
		'crypto-hmac-sha256', 'crypto-hmac-sha384', 'crypto-hmac-sha512', 'crypto-hmac-update',
		'crypto-jwk-by-kid', 'crypto-password-hash', 'crypto-password-verify', 'crypto-rsa-sign',
		'crypto-x25519-shared-secret', 'csv-emit-with-dialect', 'csv-parse-with-dialect',
		'csv-parse-with-schema', 'email-build-multipart', 'email-forward', 'email-header',
		'email-header-values', 'email-reply', 'env-flag', 'env-positional', 'ft-index-with-opts',
		'ft-search', 'ft-snippet', 'ft-tokenize', 'geo-bbox-area', 'geo-bbox-expand',
		'geo-bbox-intersects', 'geo-bearing', 'geo-point', 'geo-point-in-polygon',
		'geo-polygon-area', 'geo-polygon-perimeter', 'geo-polygon-with-holes', 'geo-within-bbox',
		'hash-blake3-xof', 'hash-equals', 'hash-hasher-update', 'hash-sri-format',
		'html-sanitize-tree-with-policy', 'html-sanitize-with-policy', 'http-header',
		'http-headers-named', 'http-ws-confirm', 'i18n-plural-category',
		'i18n-plural-category-ordinal', 'io-append-file', 'io-append-file-bytes', 'io-copy',
		'io-copy-tree', 'io-lock', 'io-open', 'io-open-with-opts', 'io-read-bytes', 'io-rename',
		'io-symlink', 'io-temp-file', 'io-write-bytes', 'io-write-file', 'io-write-file-bytes',
		'io-write-file-lines', 'io-write-line', 'json-emit-with-opts', 'json-parse-with-opts',
		'locale-collate-key', 'locale-currency-symbol', 'locale-format-number',
		'locale-format-number-with-opts', 'locale-locale-name', 'locale-lower-locale',
		'locale-parse-number-locale', 'locale-title-locale', 'locale-upper-locale', 'math-atan2',
		'math-bit-and', 'math-bit-or', 'math-bit-shift-left', 'math-bit-shift-right',
		'math-bit-xor', 'math-correlation', 'math-covariance', 'math-gcd', 'math-lcm',
		'math-log-base', 'math-percentile', 'math-quantile', 'math-round-to', 'math-wrapping-add',
		'math-wrapping-mul', 'math-wrapping-pow', 'math-wrapping-shift-left', 'math-wrapping-sub',
		'mime-get-parameter', 'mime-match-accept', 'mime-register-type', 'mime-with-charset',
		'openpgp-armor', 'openpgp-decrypt', 'openpgp-encrypt', 'openpgp-sign', 'path-append',
		'path-equals-ci', 'path-is-within', 'path-match-glob', 'path-relative', 'path-safe-join',
		'path-with-extension', 'path-with-name', 'path-with-stem', 'process-kill-group',
		'process-send-signal', 'process-wait-timeout', 'random-choose-weighted',
		'random-choose-with', 'random-crypto-int', 'random-exponential-with', 'random-float-range',
		'random-gaussian', 'random-gen-choose', 'random-gen-exponential', 'random-gen-floats',
		'random-gen-ints', 'random-gen-poisson', 'random-gen-shuffle', 'random-int-range',
		'random-next-floats-with', 'random-next-ints-with', 'random-poisson-with', 'random-sample',
		'random-shuffle-with', 're-compile-with-flags', 're-find', 're-find-all',
		're-find-all-text', 're-find-iter', 're-group', 're-group-named', 're-match-spans',
		're-matches', 're-split', 'str-at', 'str-chunks', 'str-contains', 'str-count',
		'str-ends-with', 'str-find', 'str-find-all', 'str-format', 'str-join', 'str-repeat',
		'str-rfind', 'str-split', 'str-starts-with', 'str-strip-prefix', 'str-strip-suffix',
		'str-trim-chars', 'str-trim-end-chars', 'str-trim-start-chars', 'str-windows', 'table-agg',
		'table-fill', 'table-is-missing', 'table-lag', 'table-lead', 'table-pivot', 'table-rank',
		'table-resample', 'table-unpivot', 'url-join', 'url-parse-with-opts', 'uuid-v3',
		'uuid-v3-bytes', 'uuid-v5', 'uuid-v5-bytes' {
			return 2
		}
		'crypto-blake3-mac-verify', 'crypto-ecdsa-verify', 'crypto-ed25519-verify',
		'crypto-hkdf-expand', 'crypto-hkdf-expand-sha512', 'crypto-jwt-verify',
		'crypto-rsa-verify', 'email-encode-encoded-word', 'ft-search-with-opts',
		'ft-snippet-with-opts', 'geo-distance', 'geo-distance-vincenty', 'i18n-format-message',
		'io-edit-file', 'io-seek', 'locale-collate', 'locale-collate-with-opts',
		'locale-format-currency', 'locale-format-currency-with-opts', 'locale-format-date',
		'locale-format-date-style', 'locale-format-datetime', 'locale-parse-date-locale',
		'math-clamp', 'openpgp-verify', 'process-set-window-size', 'random-choose-weighted-with',
		'random-float-range-with', 'random-gaussian-with', 'random-gen-choose-weighted',
		'random-gen-float-range', 'random-gen-gaussian', 'random-gen-int-range',
		'random-gen-sample', 'random-int-range-with', 'random-sample-weighted',
		'random-sample-with', 're-find-from', 're-replace', 're-replace-first',
		're-replace-splice', 're-split-limit', 'str-center', 'str-find-from', 'str-pad-end',
		'str-pad-start', 'str-replace', 'str-replace-exactly', 'str-replace-first', 'str-slice',
		'str-split-limit', 'table-asof-join', 'table-expanding', 'table-rolling' {
			return 3
		}
		'crypto-aead-decrypt', 'crypto-aead-encrypt', 'crypto-hkdf', 'crypto-hkdf-sha512',
		'crypto-hmac-verify', 'geo-destination', 'i18n-message', 'random-gen-sample-weighted',
		'random-sample-weighted-with', 'str-replace-n' {
			return 4
		}
		'i18n-message-or' {
			return 5
		}
		// the core pivots' column statistics (builtin_col_stat, cx-core-code#259) read
		// their column at args[0] ([\$percentile p xs]: args[1]) before any count check;
		// unhyphenated, the #415 sweep never called them (cx-core-code#462)
		'median', 'stddev' {
			return 1
		}
		'percentile' {
			return 2
		}
		else {
			if g_ring2_min_args.len > 0 {
				return g_ring2_min_args[name] or { 0 }
			}
			return 0
		}
	}
}
