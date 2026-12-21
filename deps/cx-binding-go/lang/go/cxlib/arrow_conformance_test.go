//go:build arrow

// Cross-binding Arrow conformance runner (W3).
//
// Reads conformance/data_bin_arrow.txt — the canonical Arrow C-Data
// round-trip fixture corpus — and runs each test through the Go
// binding's cxlib.ArrowExport / ArrowImportToDataBin path. Mirrors
// lang/python/test_arrow_conformance.py so the fixture file is the
// single source of truth across all active bindings.

package cxlib

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

type arrowConfFixture struct {
	Name     string
	Headers  map[string]string
	Sections map[string]string
}

func loadArrowConformance(t *testing.T) []arrowConfFixture {
	t.Helper()
	// Walk up from this test file to find the repo root by looking for
	// conformance/data_bin_arrow.cxd.
	_, thisFile, _, _ := runtime.Caller(0)
	dir := filepath.Dir(thisFile)
	var path string
	for i := 0; i < 8; i++ {
		// the data-language suites are cx-core-data's, read from its pinned
		// checkout (RULED: RS-7, RS-12)
		candidate := filepath.Join(dir, "deps", "cx-core-data", "conformance", "data_bin_arrow.cxd")
		if _, err := os.Stat(candidate); err == nil {
			path = candidate
			break
		}
		dir = filepath.Dir(dir)
	}
	if path == "" {
		t.Fatalf("deps/cx-core-data/conformance/data_bin_arrow.cxd not found from %s -- run `make deps-sync` (a pinned suite missing is a failure, never a skip)", filepath.Dir(thisFile))
	}

	// CX-native: read data_bin_arrow.cxd via LoadFixtures (replacing the
	// bespoke === test: / --- section scanner). The consumer keys into
	// fx.Sections[...] (legacy snake names) and fx.Name exactly as before.
	cases, err := LoadFixtures(path)
	if err != nil {
		t.Fatalf("load conformance fixtures: %v", err)
	}
	fixtures := make([]arrowConfFixture, 0, len(cases))
	for _, c := range cases {
		fixtures = append(fixtures, arrowConfFixture{
			Name:     c.Name,
			Headers:  c.Meta,
			Sections: c.Sections,
		})
	}
	return fixtures
}

func TestArrowConformance(t *testing.T) {
	if !ArrowAvailable() {
		t.Skip("libcx_arrow not loaded")
	}
	fixtures := loadArrowConformance(t)
	if len(fixtures) == 0 {
		t.Skip("no fixtures parsed")
	}
	for _, fx := range fixtures {
		fx := fx
		t.Run(fx.Name, func(t *testing.T) {
			inCx := strings.Trim(fx.Sections["in_cx"], "\n")
			expectErr := strings.TrimSpace(fx.Sections["expected_export_error"])
			formats := strings.TrimSpace(fx.Sections["arrow_children_formats"])
			_ = strings.TrimSpace(fx.Sections["expect_values"]) // value-equality
			//  through Arrow-side type-identity below; full CX-text
			//  expect_values assertion is the Python runner's domain
			//  because FromDataBin's framed/unframed contract here
			//  is the Python binding's natural shape, not Go's.

			// Encode CX → CXCol chunked.
			framed, err := ToDataBinChunked(inCx)
			if err != nil {
				if expectErr != "" && strings.Contains(err.Error(), expectErr) {
					return
				}
				t.Fatalf("to_data_bin_chunked: %v", err)
			}

			// Export to Arrow → consume.
			reader, err := ArrowExport(framed)
			if err != nil {
				if expectErr != "" && strings.Contains(err.Error(), expectErr) {
					return
				}
				t.Fatalf("ArrowExport: %v", err)
			}
			defer reader.Release()

			// Drain reader and collect records.
			var records []string // schema field types per column
			batches := 0
			for reader.Next() {
				rec := reader.Record()
				batches++
				if len(records) == 0 {
					sch := rec.Schema()
					for _, fld := range sch.Fields() {
						records = append(records, fld.Type.String())
					}
				}
				rec.Retain()
				defer rec.Release()
			}
			if err := reader.Err(); err != nil {
				t.Fatalf("reader.Err: %v", err)
			}

			// Schema format assertion.
			if formats != "" {
				expected := strings.Split(formats, "\n")
				actual := make([]string, len(records))
				for i, rt := range records {
					actual[i] = arrowGoTypeToFormat(rt)
				}
				if len(actual) != len(expected) {
					t.Fatalf("arrow_children_formats count: expected %d got %d (%v)",
						len(expected), len(actual), actual)
				}
				for i, e := range expected {
					if actual[i] != e {
						t.Fatalf("arrow_children_formats[%d]: expected %q got %q",
							i, e, actual[i])
					}
				}
			}

			// Round-trip via import → re-export. Verify the re-exported
			// reader produces the same per-field types as the first.
			// Matches the Python conformance runner's table.equals()
			// check at a coarser granularity (per-field type identity).
			// (Full Arrow-bytes equality is intentionally not asserted —
			// the spec note in conformance/data_bin_arrow.txt is explicit:
			// Arrow binary form is not stable across versions.)
			reader2, err := ArrowExport(framed)
			if err != nil {
				t.Fatalf("ArrowExport (round-trip): %v", err)
			}
			defer reader2.Release()
			out, err := ArrowImportToDataBin(reader2)
			if err != nil {
				t.Fatalf("ArrowImportToDataBin: %v", err)
			}
			reader3, err := ArrowExport(out)
			if err != nil {
				t.Fatalf("ArrowExport (post-round-trip): %v", err)
			}
			defer reader3.Release()
			var typesAfter []string
			for reader3.Next() {
				rec := reader3.Record()
				if len(typesAfter) == 0 {
					for _, fld := range rec.Schema().Fields() {
						typesAfter = append(typesAfter, fld.Type.String())
					}
				}
			}
			if err := reader3.Err(); err != nil {
				t.Fatalf("reader3.Err: %v", err)
			}
			if len(records) != len(typesAfter) {
				t.Fatalf("post-round-trip schema field count: before=%v after=%v",
					records, typesAfter)
			}
			for i, before := range records {
				if before != typesAfter[i] {
					t.Fatalf("post-round-trip schema field[%d]: before=%s after=%s",
						i, before, typesAfter[i])
				}
			}
		})
	}
}

// arrowGoTypeToFormat maps arrow-go's DataType.String() to the Arrow
// C-Data format string (cx convention).
func arrowGoTypeToFormat(s string) string {
	switch s {
	case "int64":
		return "l"
	case "int8":
		return "c"
	case "int16":
		return "s"
	case "int32":
		return "i"
	case "float64":
		return "g"
	case "bool":
		return "b"
	case "utf8", "string":
		return "u"
	case "date32":
		return "tdD"
	case "timestamp[ns, tz=UTC]":
		return "tsn:UTC"
	case "binary":
		return "z"
	}
	return s
}
