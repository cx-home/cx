// Package main — lanes/abi_vectors_lane.go: cx-binding-go grades itself
// against the published ABI test vectors (RULED: D75a, RS-31,
// cx-home/cx-private#1591).
//
// UNVERIFIED, TOOLCHAIN ABSENT: written to the same shape as the
// verified python and (structurally reviewed) v lanes, but this box has
// no `go` on PATH, so this file has never been compiled or run. Written
// against the real cxlib function signatures as grepped from
// lang/go/cxlib/*.go (ToXml, ToJson, ToYaml, ToToml, XmlToCx, JsonToCx,
// ToCsv, FromCsv, ToDataBin, FromDataBin, ToDataBinChunked,
// OpenTableReader, Fmt, Canonical, Hash, Eq) — the integrator or a box
// with `go` must build and run this before trusting it green.
//
// The four active bindings left cx-private for their own repositories
// (RULED: RS-12, RS-8); their four-way Layer-1 parity check
// (`test-binding-api-parity`, against cx-private's now-retired
// conformance/binding_api.cxd `[call ...]`/`[out-text ...]` mini syntax)
// retired with them. D75a's ruling: cx PUBLISHES the ABI test vectors
// instead, at conformance/abi.cxd (gradeable by `cx corpus` in the
// DOCUMENT lane, cli.md §3.11; also checked directly against libcx by
// tests/abi/c_abi_test.c in cx-private). Each binding repository grades
// ITSELF against the same file, in its own language -- this is that
// lane for go.
//
// This is a closed-vocabulary reader for exactly the section spellings
// conformance/abi.cxd uses -- not a CX parser. A section combination
// this lane does not recognize fails loudly rather than passing having
// checked nothing.
//
// Run via `make lanes` or `make check`. Exit 0 iff no vector failed.
package main

import (
	"bytes"
	"encoding/hex"
	"fmt"
	"os"
	"strings"

	cxlib "github.com/cx-home/cx/lang/go"
)

var sectionNames = []string{
	"in-cx", "in-xml", "in-json", "in-yaml", "in-csv",
	"in-a", "in-b", "in-data-bin-hex",
	"out-cx", "out-canonical", "out-hash", "out-hash-eq",
	"out-xml", "out-json", "out-yaml", "out-toml", "out-csv",
	"out-err", "out-data-bin-hex", "out-data-bin-plain-hex",
	"expected-decode-error",
}

type abiCase struct {
	id       string
	sections map[string]string
}

func findSection(span, name string) (string, bool) {
	needle := "[" + name + " [#"
	i := strings.Index(span, needle)
	if i < 0 {
		return "", false
	}
	rest := span[i+len(needle):]
	j := strings.Index(rest, "#]]")
	if j < 0 {
		return "", false
	}
	return strings.TrimSpace(rest[:j]), true
}

func parseCases(text string) []abiCase {
	var cases []abiCase
	idx := 0
	for {
		start := strings.Index(text[idx:], "[case id=")
		if start < 0 {
			break
		}
		start += idx
		idStart := start + len("[case id=")
		idEnd := idStart
		for idEnd < len(text) && text[idEnd] != ' ' && text[idEnd] != '\n' && text[idEnd] != '\t' {
			idEnd++
		}
		id := text[idStart:idEnd]
		next := strings.Index(text[idEnd:], "[case id=")
		var span string
		if next < 0 {
			span = text[idEnd:]
			idx = len(text)
		} else {
			span = text[idEnd : idEnd+next]
			idx = idEnd + next
		}
		sections := map[string]string{}
		for _, name := range sectionNames {
			if v, ok := findSection(span, name); ok {
				sections[name] = v
			}
		}
		cases = append(cases, abiCase{id: id, sections: sections})
		if next < 0 {
			break
		}
	}
	return cases
}

func hexDecodePayload(hexText string) ([]byte, error) {
	var buf bytes.Buffer
	for _, line := range strings.Split(hexText, "\n") {
		if i := strings.Index(line, "#"); i >= 0 {
			line = line[:i]
		}
		buf.WriteString(strings.Join(strings.Fields(line), ""))
	}
	return hex.DecodeString(buf.String())
}

func hexEncode(b []byte) string {
	var parts []string
	for _, x := range b {
		parts = append(parts, fmt.Sprintf("%02X", x))
	}
	return strings.Join(parts, " ")
}

func normCsv(s string) string {
	return strings.TrimSpace(strings.ReplaceAll(s, "\r\n", "\n"))
}

func jsonEq(a, b string) bool {
	strip := func(s string) string {
		return strings.Join(strings.Fields(s), "")
	}
	return strip(a) == strip(b)
}

// checkCase drives one vector through cxlib. Returns "" on pass, else
// the failure message.
func checkCase(c abiCase) string {
	inCx, hasInCx := c.sections["in-cx"]
	inXml, hasInXml := c.sections["in-xml"]
	inJson, hasInJson := c.sections["in-json"]
	inCsv, hasInCsv := c.sections["in-csv"]
	inYaml, hasInYaml := c.sections["in-yaml"]
	inA, hasInA := c.sections["in-a"]
	inB, hasInB := c.sections["in-b"]
	inHex, hasInHex := c.sections["in-data-bin-hex"]

	outCx, hasOutCx := c.sections["out-cx"]
	outCanonical, hasOutCanonical := c.sections["out-canonical"]
	outHash, hasOutHash := c.sections["out-hash"]
	outHashEq, hasOutHashEq := c.sections["out-hash-eq"]
	outXml, hasOutXml := c.sections["out-xml"]
	outJson, hasOutJson := c.sections["out-json"]
	outYaml, hasOutYaml := c.sections["out-yaml"]
	outToml, hasOutToml := c.sections["out-toml"]
	outCsv, hasOutCsv := c.sections["out-csv"]
	outErr, hasOutErr := c.sections["out-err"]
	outDataBinHex, hasOutDataBinHex := c.sections["out-data-bin-hex"]
	outDataBinPlainHex, hasOutDataBinPlainHex := c.sections["out-data-bin-plain-hex"]
	expectedDecodeError, hasExpectedDecodeError := c.sections["expected-decode-error"]

	switch {
	case hasInA && hasInB && hasOutHashEq:
		got, err := cxlib.Eq(inA, inB)
		if err != nil {
			return fmt.Sprintf("Eq: %v", err)
		}
		want := strings.TrimSpace(outHashEq) == "true"
		if got != want {
			return fmt.Sprintf("Eq mismatch: want %v got %v", want, got)
		}
	case hasInHex && hasExpectedDecodeError:
		// ToDataBinChunked/OpenTableReader take the UNFRAMED payload
		// per lang/go/cxlib/streaming_table.go's own doc comments; the
		// fixture hex already IS that unframed payload.
		payload, err := hexDecodePayload(inHex)
		if err != nil {
			return fmt.Sprintf("in-data-bin-hex: %v", err)
		}
		r, err := cxlib.OpenTableReader(payload)
		if err == nil {
			r.Close()
			return "OpenTableReader: expected a decode error, opened cleanly"
		}
		if !strings.Contains(err.Error(), strings.TrimSpace(expectedDecodeError)) {
			return fmt.Sprintf("OpenTableReader: error did not contain expected text: %v", err)
		}
	case hasInHex && hasOutCx:
		// FromDataBin expects FRAMED bytes per its doc comment; re-add
		// the [u32 LE size] header the fixture strips.
		payload, err := hexDecodePayload(inHex)
		if err != nil {
			return fmt.Sprintf("in-data-bin-hex: %v", err)
		}
		framed := make([]byte, 4+len(payload))
		size := uint32(len(payload))
		framed[0] = byte(size)
		framed[1] = byte(size >> 8)
		framed[2] = byte(size >> 16)
		framed[3] = byte(size >> 24)
		copy(framed[4:], payload)
		got, err := cxlib.FromDataBin(framed)
		if err != nil {
			return fmt.Sprintf("FromDataBin: %v", err)
		}
		if strings.TrimSpace(got) != strings.TrimSpace(outCx) {
			return fmt.Sprintf("FromDataBin mismatch\n  got:  %s\n  want: %s", got, outCx)
		}
	case hasInCx && hasOutDataBinHex:
		payload, err := cxlib.ToDataBinChunked(inCx) // unframed
		if err != nil {
			return fmt.Sprintf("ToDataBinChunked: %v", err)
		}
		want, err := hexDecodePayload(outDataBinHex)
		if err != nil {
			return fmt.Sprintf("out-data-bin-hex: %v", err)
		}
		if hexEncode(payload) != hexEncode(want) {
			return "ToDataBinChunked mismatch"
		}
	case hasInCx && hasOutDataBinPlainHex:
		// cxlib.ToDataBin returns the payload: extractBinPayload has
		// already dropped libcx's 4-byte size header (measured on box-2 —
		// the lane used to drop 4 more bytes and read a match as a mismatch).
		payload, err := cxlib.ToDataBin(inCx)
		if err != nil {
			return fmt.Sprintf("ToDataBin: %v", err)
		}
		want, err := hexDecodePayload(outDataBinPlainHex)
		if err != nil {
			return fmt.Sprintf("out-data-bin-plain-hex: %v", err)
		}
		if hexEncode(payload) != hexEncode(want) {
			return "ToDataBin mismatch"
		}
	case hasInXml && hasOutErr:
		_, err := cxlib.XmlToCx(inXml)
		if err == nil {
			return "XmlToCx: expected an error, parse succeeded"
		}
		if !strings.Contains(err.Error(), strings.TrimSpace(outErr)) {
			return fmt.Sprintf("XmlToCx: error did not contain expected text: %v", err)
		}
	case hasInYaml && hasOutErr:
		_, err := cxlib.YamlToCx(inYaml)
		if err == nil {
			return "YamlToCx: expected an error, parse succeeded"
		}
		if !strings.Contains(err.Error(), strings.TrimSpace(outErr)) {
			return fmt.Sprintf("YamlToCx: error did not contain expected text: %v", err)
		}
	case hasInXml && hasOutCx:
		got, err := cxlib.XmlToCx(inXml)
		if err != nil {
			return fmt.Sprintf("XmlToCx: %v", err)
		}
		if strings.TrimSpace(got) != strings.TrimSpace(outCx) {
			return fmt.Sprintf("XmlToCx mismatch\n  got:  %s\n  want: %s", got, outCx)
		}
	case hasInJson && hasOutCx:
		got, err := cxlib.JsonToCx(inJson)
		if err != nil {
			return fmt.Sprintf("JsonToCx: %v", err)
		}
		if strings.TrimSpace(got) != strings.TrimSpace(outCx) {
			return fmt.Sprintf("JsonToCx mismatch\n  got:  %s\n  want: %s", got, outCx)
		}
	case hasInCsv && hasOutCx:
		got, err := cxlib.FromCsv(inCsv)
		if err != nil {
			return fmt.Sprintf("FromCsv: %v", err)
		}
		if strings.TrimSpace(got) != strings.TrimSpace(outCx) {
			return fmt.Sprintf("FromCsv mismatch\n  got:  %s\n  want: %s", got, outCx)
		}
	case hasInCx && hasOutCsv:
		got, err := cxlib.ToCsv(inCx)
		if err != nil {
			return fmt.Sprintf("ToCsv: %v", err)
		}
		if normCsv(got) != normCsv(outCsv) {
			return fmt.Sprintf("ToCsv mismatch\n  got:  %s\n  want: %s", got, outCsv)
		}
	case hasInCx && hasOutXml:
		got, err := cxlib.ToXml(inCx)
		if err != nil {
			return fmt.Sprintf("ToXml: %v", err)
		}
		if strings.TrimSpace(got) != strings.TrimSpace(outXml) {
			return fmt.Sprintf("ToXml mismatch\n  got:  %s\n  want: %s", got, outXml)
		}
	case hasInCx && hasOutJson:
		got, err := cxlib.ToJson(inCx)
		if err != nil {
			return fmt.Sprintf("ToJson: %v", err)
		}
		if !jsonEq(got, outJson) {
			return fmt.Sprintf("ToJson mismatch\n  got:  %s\n  want: %s", got, outJson)
		}
	case hasInCx && hasOutYaml:
		got, err := cxlib.ToYaml(inCx)
		if err != nil {
			return fmt.Sprintf("ToYaml: %v", err)
		}
		if strings.TrimSpace(got) != strings.TrimSpace(outYaml) {
			return fmt.Sprintf("ToYaml mismatch\n  got:  %s\n  want: %s", got, outYaml)
		}
	case hasInCx && hasOutToml:
		got, err := cxlib.ToToml(inCx)
		if err != nil {
			return fmt.Sprintf("ToToml: %v", err)
		}
		if strings.TrimSpace(got) != strings.TrimSpace(outToml) {
			return fmt.Sprintf("ToToml mismatch\n  got:  %s\n  want: %s", got, outToml)
		}
	case hasInCx && hasOutCanonical:
		got, err := cxlib.Canonical(inCx)
		if err != nil {
			return fmt.Sprintf("Canonical: %v", err)
		}
		if strings.TrimSpace(got) != strings.TrimSpace(outCanonical) {
			return fmt.Sprintf("Canonical mismatch\n  got:  %s\n  want: %s", got, outCanonical)
		}
	case hasInCx && hasOutHash:
		got, err := cxlib.Hash(inCx)
		if err != nil {
			return fmt.Sprintf("Hash: %v", err)
		}
		if strings.TrimSpace(got) != strings.TrimSpace(outHash) {
			return fmt.Sprintf("Hash mismatch\n  got:  %s\n  want: %s", got, outHash)
		}
	case hasInCx && hasOutCx:
		got, err := cxlib.Fmt(inCx)
		if err != nil {
			return fmt.Sprintf("Fmt: %v", err)
		}
		if strings.TrimSpace(got) != strings.TrimSpace(outCx) {
			return fmt.Sprintf("Fmt mismatch\n  got:  %s\n  want: %s", got, outCx)
		}
	default:
		return "no cxlib entry point recognized for this case's section combination -- this lane's vocabulary needs a new arm"
	}
	return ""
}

func main() {
	// The Makefile runs this from lanes/ (its own module) and passes the
	// vectors' path; run by hand from the repository root, the default holds.
	path := "deps/cx-core-code/conformance/abi.cxd"
	if len(os.Args) > 1 {
		path = os.Args[1]
	}
	data, err := os.ReadFile(path)
	if err != nil {
		fmt.Fprintf(os.Stderr, "abi_vectors_lane: %v -- run `make deps` first (see deps.cxd)\n", err)
		os.Exit(2)
	}
	cases := parseCases(string(data))
	if len(cases) == 0 {
		fmt.Fprintf(os.Stderr, "abi_vectors_lane: parsed zero [case id=...] elements out of %s\n", path)
		os.Exit(2)
	}
	nFailed := 0
	for _, c := range cases {
		if msg := checkCase(c); msg != "" {
			nFailed++
			fmt.Fprintf(os.Stderr, "FAIL %s: %s\n", c.id, msg)
		} else {
			fmt.Printf("ok   abi-vector %s\n", c.id)
		}
	}
	fmt.Printf("abi vectors: %d/%d passed (%s, RULED: D75a, RS-31)\n", len(cases)-nFailed, len(cases), path)
	if nFailed > 0 {
		os.Exit(1)
	}
}
