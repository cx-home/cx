module cxnet

import code { crypto_hmac }
import crypto.sha256
import encoding.hex
import time

// s3_sigv4.v — AWS Signature Version 4 for S3-compatible peers (AWS S3, MinIO,
// R2, B2, Wasabi). Moved here out of cx-platform-store's store_remote.v
// (DESIGN-2125 §3.1, piece P4; https://github.com/cx-home/cx-private/issues/2125):
// cx-platform/s3 and io's s3:// carrier sign with it, and the store's s3
// substrate imports it from here instead of keeping its own copy.
//
// Profile-invariant: no socket, no os call — the signing is arithmetic over
// strings, so every build that carries cxnet carries it.

const sigv4_unreserved = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~'

// aws_uri_encode percent-encodes per the SigV4 rule: every byte except the
// unreserved set is %XX (uppercase hex). When encode_slash is false, '/' is
// preserved (canonical URI paths); when true, '/' is encoded (query values).
pub fn aws_uri_encode(s string, encode_slash bool) string {
	mut out := []u8{}
	for c in s.bytes() {
		if sigv4_unreserved.contains_u8(c) {
			out << c
		} else if c == `/` && !encode_slash {
			out << c
		} else {
			out << `%`
			out << aws_hex_digit(c >> 4)
			out << aws_hex_digit(c & 0x0F)
		}
	}
	return out.bytestr()
}

fn aws_hex_digit(v u8) u8 {
	return if v < 10 { `0` + v } else { `A` + (v - 10) }
}

fn sigv4_hmac256(key []u8, msg string) []u8 {
	return crypto_hmac('sha256', key, msg.bytes()) or { []u8{} }
}

// sigv4_sha256_hex — the lowercase hex SHA-256 of `data` (the payload hash
// and the canonical-request hash of SigV4).
pub fn sigv4_sha256_hex(data []u8) string {
	return hex.encode(sha256.sum256(data))
}

// sigv4_signing_key derives the AWS4 signing key:
//   kDate=HMAC("AWS4"+secret, date); kRegion=HMAC(kDate, region);
//   kService=HMAC(kRegion, service); kSigning=HMAC(kService, "aws4_request").
pub fn sigv4_signing_key(secret string, datestamp string, region string, service string) []u8 {
	k_date := sigv4_hmac256(('AWS4' + secret).bytes(), datestamp)
	k_region := sigv4_hmac256(k_date, region)
	k_service := sigv4_hmac256(k_region, service)
	return sigv4_hmac256(k_service, 'aws4_request')
}

// sigv4_sign computes the final hex signature over a string-to-sign.
pub fn sigv4_sign(secret string, datestamp string, region string, service string, string_to_sign string) string {
	key := sigv4_signing_key(secret, datestamp, region, service)
	return hex.encode(sigv4_hmac256(key, string_to_sign))
}

// SigV4Request — what one signed S3 request is made of. `host` is the exact
// Host header the transport sends (core's http client sends the bare host, no
// port); `canonical_uri` is the URI-encoded path; `query` the canonical
// (sorted, encoded) query string; `amz_headers` any further x-amz-* headers
// to send and sign (e.g. x-amz-copy-source), lowercase names.
pub struct SigV4Request {
pub:
	method        string
	host          string
	canonical_uri string
	query         string
	body          []u8
	amz_headers   [][]string
	access        string
	secret        string
	region        string
	amzdate       string // YYYYMMDDTHHMMSSZ
	datestamp     string // YYYYMMDD
}

// sigv4_s3_headers builds the SigV4 Authorization + x-amz-* headers for one S3
// request, as the extra-headers list for the transport. The signed header set
// is host, x-amz-content-sha256, x-amz-date and every header of amz_headers,
// sorted by name (SigV4's canonical order).
pub fn sigv4_s3_headers(r SigV4Request) [][]string {
	payload_hash := sigv4_sha256_hex(r.body)
	mut hs := [['host', r.host], ['x-amz-content-sha256', payload_hash],
		['x-amz-date', r.amzdate]]
	for h in r.amz_headers {
		hs << [h[0].to_lower(), h[1].trim_space()]
	}
	hs.sort_with_compare(fn (a &[]string, b &[]string) int {
		return compare_strings(a[0], b[0])
	})
	mut canonical_headers := ''
	mut names := []string{}
	for h in hs {
		canonical_headers += '${h[0]}:${h[1]}\n'
		names << h[0]
	}
	signed_headers := names.join(';')
	canonical_request := '${r.method}\n${r.canonical_uri}\n${r.query}\n${canonical_headers}\n${signed_headers}\n${payload_hash}'
	scope := '${r.datestamp}/${r.region}/s3/aws4_request'
	string_to_sign := 'AWS4-HMAC-SHA256\n${r.amzdate}\n${scope}\n${sigv4_sha256_hex(canonical_request.bytes())}'
	signature := sigv4_sign(r.secret, r.datestamp, r.region, 's3', string_to_sign)
	auth := 'AWS4-HMAC-SHA256 Credential=${r.access}/${scope}, SignedHeaders=${signed_headers}, Signature=${signature}'
	mut out := [['x-amz-date', r.amzdate], ['x-amz-content-sha256', payload_hash]]
	for h in r.amz_headers {
		out << [h[0].to_lower(), h[1]]
	}
	out << ['Authorization', auth]
	return out
}

// sigv4_canonical_query — the canonical query of SigV4: each name and value
// URI-encoded (slash encoded), the pairs sorted by name.
pub fn sigv4_canonical_query(params [][]string) string {
	mut ps := params.map([aws_uri_encode(it[0], true), aws_uri_encode(it[1], true)])
	ps.sort_with_compare(fn (a &[]string, b &[]string) int {
		c := compare_strings(a[0], b[0])
		return if c != 0 { c } else { compare_strings(a[1], b[1]) }
	})
	return ps.map('${it[0]}=${it[1]}').join('&')
}

// amz_timestamps returns (amzdate "YYYYMMDDTHHMMSSZ", datestamp "YYYYMMDD") in UTC.
pub fn amz_timestamps() (string, string) {
	t := time.utc()
	datestamp := '${t.year:04d}${t.month:02d}${t.day:02d}'
	amzdate := '${datestamp}T${t.hour:02d}${t.minute:02d}${t.second:02d}Z'
	return amzdate, datestamp
}
