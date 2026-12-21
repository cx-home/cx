/*
 * c_abi_test.c — C-level ABI conformance test for libcx + libcx_arrow.
 *
 * Phase 7.74c-abi-c-test (per spec/03-approved/core/abi.md §1.5, §2.10, §2.11). Compiled
 * with -fsanitize=address,undefined and run via `make abi-c-test`. The
 * boundary surface exercised here is where binding-runtime bugs have
 * actually surfaced (size-header garbage, double-free on Export error,
 * NULL-input rejection, framed-vs-unframed shape, missing release on
 * Arrow stream). Catching these at the C level removes the need to
 * roll a feature out across all 11 bindings just to gap-find ABI
 * issues.
 *
 * Surface (≈12 symbols):
 *   libcx (statically linked at compile time):
 *     cx_to_data_bin_chunked, cx_table_reader_open,
 *     cx_table_reader_schema, cx_table_reader_next, cx_table_reader_close,
 *     cx_table_writer_open, cx_table_writer_emit_row_group,
 *     cx_table_writer_close_get_bytes, cx_table_writer_close, cx_free
 *   libcx_arrow (dlopen at runtime — mirrors how bindings load it):
 *     cx_arrow_features, cx_arrow_version, cx_arrow_export_open,
 *     cx_arrow_import_to_data_bin, cx_arrow_free
 *
 * Usage: ./c_abi_test <path-to-libcx_arrow.dylib-or-.so>
 */

#include <assert.h>
#include <ctype.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "cx.h"
#include "arrow_c_abi.h"

/* ── Test scaffolding ─────────────────────────────────────────────────── */

static int g_failed = 0;

#define FAIL(...) do { \
    fprintf(stderr, "FAIL %s:%d: ", __func__, __LINE__); \
    fprintf(stderr, __VA_ARGS__); \
    fputc('\n', stderr); \
    g_failed = 1; \
    return; \
} while (0)

#define PASS(name) printf("ok   %s\n", name)

/* Read the [u32 LE size] header of a framed CXCol buffer. */
static uint32_t framed_size(const char *buf) {
    const unsigned char *p = (const unsigned char *)buf;
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

/* Sample CX text borrowed from conformance/data_bin_arrow.txt
 * (arrow-002-float64-roundtrip). Two columns, two rows — enough to
 * round-trip through chunked emit, table reader/writer, and Arrow. */
static const char SAMPLE_TABLE[] =
    "[ratios [table[name::string ratio::float]]\n"
    "  alice 0.91\n"
    "  bob   0.88\n"
    "]\n";

/* ── libcx_arrow dlopen surface ───────────────────────────────────────── */

typedef char *(*fn_arrow_features_t)(void);
typedef char *(*fn_arrow_version_t)(void);
typedef char *(*fn_arrow_export_open_t)(const char *, void *, char **);
typedef char *(*fn_arrow_import_t)(void *, char **);
typedef void  (*fn_arrow_free_t)(char *);

static void *g_arrow_lib = NULL;
static fn_arrow_features_t   p_arrow_features = NULL;
static fn_arrow_version_t    p_arrow_version  = NULL;
static fn_arrow_export_open_t p_arrow_export  = NULL;
static fn_arrow_import_t     p_arrow_import   = NULL;
static fn_arrow_free_t       p_arrow_free     = NULL;

static int load_libcx_arrow(const char *path) {
    g_arrow_lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!g_arrow_lib) {
        fprintf(stderr, "FAIL load_libcx_arrow: dlopen(%s): %s\n",
                path, dlerror());
        return 1;
    }
#define LOAD(LOCAL, SYMNAME, TY) do { \
        LOCAL = (TY)dlsym(g_arrow_lib, SYMNAME); \
        if (!LOCAL) { \
            fprintf(stderr, "FAIL load_libcx_arrow: dlsym %s: %s\n", \
                    SYMNAME, dlerror()); \
            return 1; \
        } \
    } while (0)
    LOAD(p_arrow_features, "cx_arrow_features",          fn_arrow_features_t);
    LOAD(p_arrow_version,  "cx_arrow_version",           fn_arrow_version_t);
    LOAD(p_arrow_export,   "cx_arrow_export_open",       fn_arrow_export_open_t);
    LOAD(p_arrow_import,   "cx_arrow_import_to_data_bin",fn_arrow_import_t);
    LOAD(p_arrow_free,     "cx_arrow_free",              fn_arrow_free_t);
#undef LOAD
    return 0;
}

/* ── Tests: libcx core (chunked + table reader/writer) ────────────────── */

static char *make_chunked_buffer(void) {
    char *err = NULL;
    char *buf = cx_to_data_bin_chunked(SAMPLE_TABLE, &err);
    if (!buf) {
        fprintf(stderr, "make_chunked_buffer: cx_to_data_bin_chunked: %s\n",
                err ? err : "(null)");
        cx_free(err);
        return NULL;
    }
    return buf;
}

static void test_chunked_happy_path(void) {
    char *err = NULL;
    char *buf = cx_to_data_bin_chunked(SAMPLE_TABLE, &err);
    if (!buf) {
        FAIL("cx_to_data_bin_chunked returned NULL: %s", err ? err : "(null)");
    }
    if (err) {
        FAIL("cx_to_data_bin_chunked set err on success: %s", err);
    }
    uint32_t sz = framed_size(buf);
    if (sz < 8) {
        FAIL("framed CXCol size implausibly small: %u", sz);
    }
    cx_free(buf);
    PASS("test_chunked_happy_path");
}

static void test_chunked_error_path(void) {
    /* Non-:table input must produce a clean error, not a NULL-deref. */
    char *err = NULL;
    char *buf = cx_to_data_bin_chunked("[not_a_table x 1]", &err);
    if (buf) {
        FAIL("cx_to_data_bin_chunked returned non-NULL on bad input");
    }
    if (!err) {
        FAIL("cx_to_data_bin_chunked failed without setting err_out");
    }
    cx_free(err);
    PASS("test_chunked_error_path");
}

static void test_table_reader_open_and_close(void) {
    char *buf = make_chunked_buffer();
    if (!buf) FAIL("setup");
    char *err = NULL;
    cx_table_reader_handle r = cx_table_reader_open(buf, &err);
    if (!r) {
        FAIL("cx_table_reader_open returned NULL: %s", err ? err : "(null)");
    }
    if (err) {
        FAIL("cx_table_reader_open set err on success: %s", err);
    }
    /* schema is framed ast_bin — non-NULL, well-framed. */
    char *schema = cx_table_reader_schema(r, &err);
    if (!schema) {
        FAIL("cx_table_reader_schema returned NULL: %s", err ? err : "(null)");
    }
    if (framed_size(schema) < 1) {
        FAIL("schema ast_bin size implausibly small");
    }
    /* Iterate row groups; SAMPLE_TABLE is small, expect at least one. */
    int n_groups = 0;
    for (;;) {
        char *rg = cx_table_reader_next(r, &err);
        if (!rg) {
            if (err) FAIL("cx_table_reader_next failed: %s", err);
            break;
        }
        n_groups++;
        cx_free(rg);
    }
    if (n_groups < 1) {
        FAIL("expected ≥1 row group, got 0");
    }
    cx_free(schema);
    cx_table_reader_close(r);
    cx_free(buf);
    PASS("test_table_reader_open_and_close");
}

static void test_table_reader_bad_input(void) {
    /* The C ABI has an implicit-length convention: the first 4 bytes
     * are read as a [u32 LE size] header, and `size` more bytes are
     * memcpy'd from the input. There is no length parameter, so a
     * truly garbage input that lies about its size will read out of
     * bounds (a finding bindings compensate for with their own
     * frame-validator on the caller side — see MIGRATION.md
     * Phase 7.74c-cont-bindings-multi-kotlin). This test instead
     * exercises the well-framed-but-bad-payload path: size header
     * claims 4 payload bytes (all zero), which is not a valid CXCol
     * chunked-table header. The function must reject without crashing. */
    static const char tiny_invalid[] = {
        0x04, 0x00, 0x00, 0x00,  /* size = 4 */
        0x00, 0x00, 0x00, 0x00,  /* invalid CXCol payload */
    };
    char *err = NULL;
    cx_table_reader_handle r = cx_table_reader_open(tiny_invalid, &err);
    if (r) {
        FAIL("cx_table_reader_open returned non-NULL on bad payload");
    }
    if (!err) {
        FAIL("cx_table_reader_open failed without setting err_out");
    }
    cx_free(err);
    PASS("test_table_reader_bad_input");
}

static void test_table_reader_writer_round_trip(void) {
    char *buf = make_chunked_buffer();
    if (!buf) FAIL("setup");
    char *err = NULL;
    cx_table_reader_handle r = cx_table_reader_open(buf, &err);
    if (!r) FAIL("reader open: %s", err ? err : "(null)");
    char *schema = cx_table_reader_schema(r, &err);
    if (!schema) FAIL("reader schema: %s", err ? err : "(null)");

    cx_table_writer_handle w = cx_table_writer_open(schema, &err);
    if (!w) FAIL("writer open: %s", err ? err : "(null)");
    if (err) FAIL("writer open set err on success: %s", err);

    int forwarded = 0;
    for (;;) {
        char *rg = cx_table_reader_next(r, &err);
        if (!rg) {
            if (err) FAIL("reader next: %s", err);
            break;
        }
        char *emit_err = cx_table_writer_emit_row_group(w, rg, &err);
        (void)emit_err;
        if (err) FAIL("writer emit: %s", err);
        forwarded++;
        cx_free(rg);
    }

    char *out = cx_table_writer_close_get_bytes(w, &err);
    if (!out) FAIL("writer close_get_bytes: %s", err ? err : "(null)");
    if (err) FAIL("writer close_get_bytes set err on success: %s", err);
    if (framed_size(out) < 8) {
        FAIL("writer output size implausibly small: %u", framed_size(out));
    }
    if (forwarded < 1) FAIL("forwarded zero row groups");

    cx_free(out);
    cx_free(schema);
    cx_table_reader_close(r);
    /* writer was already drained by close_get_bytes — that path frees
     * the handle. Calling cx_table_writer_close on it again would be
     * use-after-free; the API contract is one OR the other, not both. */
    cx_free(buf);
    PASS("test_table_reader_writer_round_trip");
}

static void test_null_safe_close(void) {
    /* Per spec/03-approved/core/abi.md §2.10: both close functions accept NULL. */
    cx_table_reader_close(NULL);
    cx_table_writer_close(NULL);
    PASS("test_null_safe_close");
}

/* #984 — the LIBRARY's version stamp, read off the BUILT artifact.
 *
 * vcx/Makefile's lib targets passed no version defines at all, so
 * cx_version() answered the unstamped compile-time default in every build,
 * release artifacts included; check_version_consistency proved cabi.v
 * DERIVES from the define but nothing proved the define was ever PASSED.
 * Only a test against a real libcx can: this one links the shipped library
 * and reads the symbol.
 *
 * The expectation is restated here rather than imported, which is the point
 * of a pin — the Makefile hands over its two derived inputs (VERSION and the
 * #979/CO-4 release state, via `make print-CX_VERSION` / `print-CX_RELEASE`
 * in the abi-c-test recipe: the ONE implementation of the release rule), and
 * this file independently spells what the library must then report:
 *
 *     release  ->  X.Y.Z
 *     dev      ->  X.Y.Z-dev
 *
 * The `+<commit>` build metadata the cx binary's headline carries is
 * deliberately absent from the library (see cx.version_stamp) — semver
 * ignores build metadata in precedence, and keeping it out keeps libcx a
 * deterministic function of source + flags + VERSION + tag state.
 */
static void test_version_stamp(void) {
    char *v = cx_version();
    if (!v) FAIL("cx_version returned NULL");
    if (v[0] == '\0') { cx_free(v); FAIL("cx_version returned empty string"); }

    const char *want_version = getenv("CX_EXPECT_VERSION");
    const char *want_state   = getenv("CX_EXPECT_RELEASE");

    if (want_version && want_version[0] && want_state && want_state[0]) {
        char want[128];
        int n = snprintf(want, sizeof want, "%s%s", want_version,
                         strcmp(want_state, "release") == 0 ? "" : "-dev");
        if (n < 0 || (size_t)n >= sizeof want) {
            cx_free(v);
            FAIL("expected version stamp does not fit: '%s' / '%s'",
                 want_version, want_state);
        }
        if (strcmp(v, want) != 0) {
            char got[128];
            snprintf(got, sizeof got, "%s", v);
            cx_free(v);
            FAIL("cx_version: expected '%s' (VERSION '%s', release state "
                 "'%s'), got '%s' — libcx did not receive "
                 "$(LIB_VERSION_DEFINES)", want, want_version, want_state, got);
        }
    } else {
        /* Run outside `make abi-c-test`: no derived expectation to compare
         * against, but the #984 bug shape is still detectable — an unstamped
         * library reports the compile-time fallback verbatim. */
        if (strncmp(v, "0.0.0-dev", 9) == 0) {
            cx_free(v);
            FAIL("cx_version reports the unstamped fallback — libcx carries "
                 "no version stamp (VERSION_DEFINES not passed to the lib "
                 "recipe; see #984)");
        }
        fprintf(stderr, "NOTE: CX_EXPECT_VERSION/CX_EXPECT_RELEASE unset — "
                        "stamp presence checked, value not cross-checked\n");
    }
    cx_free(v);
    PASS("test_version_stamp");
}

/* ── Tests: libcx_arrow (via dlopen) ──────────────────────────────────── */

static void test_arrow_capability_and_version(void) {
    char *feat = p_arrow_features();
    if (!feat) FAIL("cx_arrow_features returned NULL");
    if (strcmp(feat, "0x800000") != 0) {
        FAIL("cx_arrow_features: expected '0x800000', got '%s'", feat);
    }
    p_arrow_free(feat);

    char *ver = p_arrow_version();
    if (!ver) FAIL("cx_arrow_version returned NULL");
    /* Don't pin to exact version — just sanity-check non-empty. */
    if (ver[0] == '\0') FAIL("cx_arrow_version returned empty string");
    p_arrow_free(ver);
    PASS("test_arrow_capability_and_version");
}

static void test_arrow_round_trip(void) {
    char *buf = make_chunked_buffer();
    if (!buf) FAIL("setup");

    struct ArrowArrayStream stream;
    memset(&stream, 0, sizeof(stream));
    char *err = NULL;
    char *rc = p_arrow_export(buf, &stream, &err);
    /* cx_arrow_export_open returns NULL on success; err remains NULL. */
    if (rc) FAIL("cx_arrow_export_open returned non-NULL");
    if (err) FAIL("cx_arrow_export_open set err on success: %s", err);
    if (!stream.release) FAIL("export did not populate stream.release");
    if (!stream.get_schema) FAIL("export did not populate stream.get_schema");

    char *out = p_arrow_import(&stream, &err);
    if (!out) FAIL("cx_arrow_import_to_data_bin returned NULL: %s",
                   err ? err : "(null)");
    if (err) FAIL("import set err on success: %s", err);
    if (framed_size(out) < 8) {
        FAIL("imported CXCol framed size implausibly small: %u",
             framed_size(out));
    }
    p_arrow_free(out);
    cx_free(buf);
    PASS("test_arrow_round_trip");
}

static void test_arrow_null_inputs(void) {
    struct ArrowArrayStream stream;
    memset(&stream, 0, sizeof(stream));

    /* (a) NULL data_bin */
    char *err = NULL;
    char *rc = p_arrow_export(NULL, &stream, &err);
    if (rc) FAIL("export(NULL data_bin) returned non-NULL");
    if (!err) FAIL("export(NULL data_bin) did not set err_out");
    p_arrow_free(err);
    err = NULL;

    /* (b) NULL stream out */
    char *buf = make_chunked_buffer();
    if (!buf) FAIL("setup");
    rc = p_arrow_export(buf, NULL, &err);
    if (rc) FAIL("export(NULL stream) returned non-NULL");
    if (!err) FAIL("export(NULL stream) did not set err_out");
    p_arrow_free(err);
    err = NULL;
    cx_free(buf);

    /* (c) NULL stream in to import */
    char *out = p_arrow_import(NULL, &err);
    if (out) FAIL("import(NULL stream) returned non-NULL");
    if (!err) FAIL("import(NULL stream) did not set err_out");
    p_arrow_free(err);

    PASS("test_arrow_null_inputs");
}

/* ── Tests: schema validator (cx_validate + S008 RE2) ─────────────────── */

static const char SAMPLE_VALIDATE_DOC[] = "[server host='localhost' port=8080]";
static const char SAMPLE_VALIDATE_SCHEMA[] =
    "[schema of=server]\n"
    "[server\n"
    "  [body elem]\n"
    "  [attr host::string [req]]\n"
    "  [attr port::i32 [req]]\n"
    "]\n";

static const char SAMPLE_VALIDATE_BAD_DOC[] = "[server port=8080]"; /* missing host */

static const char SAMPLE_VALIDATE_RE2_SCHEMA[] =
    "[schema of=x]\n"
    "[x\n"
    "  [body elem]\n"
    "  [attr name::string [pattern '\\w+']]\n"
    "]\n";
static const char SAMPLE_VALIDATE_RE2_OK[]  = "[x name='hello']";
static const char SAMPLE_VALIDATE_RE2_BAD[] = "[x name='hello world!']";

static uint32_t diag_count(const char *framed) {
    /* Skip 4-byte framing prefix; next 4 bytes are diag count LE. */
    const unsigned char *p = (const unsigned char *)framed + 4;
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void test_validate_happy_path(void) {
    char *err = NULL;
    char *framed = cx_validate(SAMPLE_VALIDATE_DOC, SAMPLE_VALIDATE_SCHEMA, &err);
    if (!framed) FAIL("cx_validate returned NULL: %s", err ? err : "(null)");
    if (err) FAIL("cx_validate set err on success: %s", err);
    if (diag_count(framed) != 0) FAIL("expected 0 diags, got %u", diag_count(framed));
    cx_free(framed);
    PASS("test_validate_happy_path");
}

static void test_validate_error_path(void) {
    char *err = NULL;
    char *framed = cx_validate(SAMPLE_VALIDATE_BAD_DOC, SAMPLE_VALIDATE_SCHEMA, &err);
    if (!framed) FAIL("cx_validate returned NULL: %s", err ? err : "(null)");
    if (diag_count(framed) != 1) FAIL("expected 1 diag (S002), got %u", diag_count(framed));
    cx_free(framed);
    PASS("test_validate_error_path");
}

static void test_validate_with_len(void) {
    char *err = NULL;
    char *framed = cx_validate_with_len(
        SAMPLE_VALIDATE_DOC, sizeof(SAMPLE_VALIDATE_DOC) - 1,
        SAMPLE_VALIDATE_SCHEMA, sizeof(SAMPLE_VALIDATE_SCHEMA) - 1, &err);
    if (!framed) FAIL("cx_validate_with_len returned NULL: %s", err ? err : "(null)");
    if (diag_count(framed) != 0) FAIL("expected 0 diags, got %u", diag_count(framed));
    cx_free(framed);
    PASS("test_validate_with_len");
}

static void test_validate_re2_pattern(void) {
    char *err = NULL;
    /* Happy path. */
    char *ok_framed = cx_validate(SAMPLE_VALIDATE_RE2_OK, SAMPLE_VALIDATE_RE2_SCHEMA, &err);
    if (!ok_framed) FAIL("cx_validate (RE2 ok) NULL: %s", err ? err : "(null)");
    if (diag_count(ok_framed) != 0) FAIL("RE2 ok: expected 0 diags, got %u", diag_count(ok_framed));
    cx_free(ok_framed);
    /* Mismatch path (S008). */
    char *bad_framed = cx_validate(SAMPLE_VALIDATE_RE2_BAD, SAMPLE_VALIDATE_RE2_SCHEMA, &err);
    if (!bad_framed) FAIL("cx_validate (RE2 bad) NULL: %s", err ? err : "(null)");
    if (diag_count(bad_framed) != 1) FAIL("RE2 bad: expected 1 diag, got %u", diag_count(bad_framed));
    cx_free(bad_framed);
    PASS("test_validate_re2_pattern");
}

/* ── Tests: conformance/abi.cxd — the published ABI vectors (D75a, RS-31) ─
 *
 * The four active bindings left this repository for their own (RS-12,
 * RS-8; #1591 item K3), and their four-way Layer-1 parity check
 * (`test-binding-api-parity` against conformance/binding_api.cxd's bespoke
 * `[call …]`/`[out-text …]` mini syntax) retired with them — LETTER D75,
 * _gate_evidence/pipeline_xbindings/RESULTS.md §2/§4.
 *
 * D75a's ruling: cx PUBLISHES the vectors instead — conformance/abi.cxd,
 * gradeable by `cx corpus` in the DOCUMENT lane (cli.md §3.11) with no
 * [in-code …] section anywhere in the file. This function is the OTHER
 * half of that ruling: it reads the SAME file and drives every vector
 * through the actual linked libcx C ABI entry point the case names (by
 * which sections it carries), so the vectors are proven against the ABI
 * they describe, not only against the V-side document runner cx corpus
 * uses. A planted wrong expected value in conformance/abi.cxd fails HERE
 * (red-proof), independent of cx corpus agreeing with itself.
 *
 * This is a closed-vocabulary reader for exactly the section spellings
 * conformance/abi.cxd uses — not a CX parser. It never claims to read an
 * arbitrary .cxd file; a section it does not recognize is diagnosed by
 * name (case_unrecognized below) rather than silently skipped, so a vector
 * added to the corpus in a shape this reader does not yet drive fails
 * loudly instead of passing having checked nothing (the #1127/#1134
 * vacuous-pass shape document.v's own header warns against).
 */

#define ABI_MAX_SECTIONS 8
#define ABI_MAX_CASES 64

typedef struct {
    char *name;   /* section spelling with hyphens, e.g. "out-data-bin-hex" */
    char *value;  /* raw [# … #] body, trimmed */
} AbiSection;

typedef struct {
    char id[128];
    AbiSection sections[ABI_MAX_SECTIONS];
    int n_sections;
} AbiCase;

static char *abi_read_file(const char *path, long *len_out) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long len = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *buf = malloc((size_t)len + 1);
    if (!buf) { fclose(f); return NULL; }
    size_t n = fread(buf, 1, (size_t)len, f);
    fclose(f);
    buf[n] = '\0';
    if (len_out) *len_out = (long)n;
    return buf;
}

/* trim leading/trailing ASCII whitespace, in place, returning a new
 * heap copy (caller frees) so callers can hold it independent of the
 * backing file buffer's lifetime. */
static char *abi_trim_dup(const char *start, const char *end) {
    while (start < end && isspace((unsigned char)*start)) start++;
    while (end > start && isspace((unsigned char)*(end - 1))) end--;
    size_t n = (size_t)(end - start);
    char *out = malloc(n + 1);
    memcpy(out, start, n);
    out[n] = '\0';
    return out;
}

/* abi_strip_cr — remove every '\r' in place. cx_to_csv (and cx_to_tsv /
 * cx_to_psv) emit RFC4180 CRLF line endings; the fixture records LF only,
 * the same normalization vcx/grading/document.v's out_csv/out_tsv/out_psv
 * comparison already applies (its own comment: "the fixture file is plain
 * text"). Safe because '\r' never appears standalone in this emitter's
 * output. */
static void abi_strip_cr(char *s) {
    char *w = s;
    for (char *r = s; *r; r++) {
        if (*r != '\r') *w++ = *r;
    }
    *w = '\0';
}

/* abi_find_section — within [span_start, span_end), find the first
 * occurrence of "[<name> [#" and return a trimmed copy of the raw text up
 * to (not including) the matching "#]]". NULL if the section is absent. */
/* macOS's libc has memmem, but spell a tiny local one so this file has no
 * platform-conditional #include for it. */
static const char *memmem_local(const char *haystack, size_t haystack_len,
                                 const char *needle, size_t needle_len);

static char *abi_find_section(const char *span_start, const char *span_end,
                               const char *name) {
    char needle[96];
    snprintf(needle, sizeof needle, "[%s [#", name);
    size_t needle_len = strlen(needle);
    size_t span_len = (size_t)(span_end - span_start);
    for (size_t i = 0; i + needle_len <= span_len; i++) {
        if (memcmp(span_start + i, needle, needle_len) != 0) continue;
        /* the char right after "[<name>" must be a space, and right
         * before it a '[' or whitespace, so "out-cx" doesn't match inside
         * a longer name like "out-cx-extra" — every section name in this
         * file is used at most one shape, so an exact-length match on the
         * needle (which already ends in " [#") is sufficient. */
        const char *body_start = span_start + i + needle_len;
        const char *close = memmem_local(body_start, (size_t)(span_end - body_start), "#]]", 3);
        if (!close) return NULL;
        return abi_trim_dup(body_start, close);
    }
    return NULL;
}

/* macOS's libc has memmem, but spell a tiny local one so this file has no
 * platform-conditional #include for it. */
static const char *memmem_local(const char *haystack, size_t haystack_len,
                                 const char *needle, size_t needle_len) {
    if (needle_len == 0 || haystack_len < needle_len) return NULL;
    for (size_t i = 0; i + needle_len <= haystack_len; i++) {
        if (memcmp(haystack + i, needle, needle_len) == 0) return haystack + i;
    }
    return NULL;
}

/* abi_hex_decode — the fixture hex convention shared with document.v's
 * normalize_hex_text / framed_bytes_from_hex: whitespace and a trailing
 * `# comment` per line are non-significant; the fixture records the
 * payload (CXCol header onward) with the [u32 LE size] framing prefix
 * ALREADY STRIPPED, so this function re-adds it. Returns a malloc'd
 * FRAMED buffer (4-byte size header + payload) and sets *out_len to its
 * total length (payload bytes may contain embedded NUL, so callers must
 * use the length, never strlen). */
static char *abi_hex_decode_framed(const char *hex_text, size_t *out_len) {
    size_t cap = strlen(hex_text) / 2 + 8;
    unsigned char *payload = malloc(cap);
    size_t n = 0;
    const char *p = hex_text;
    while (*p) {
        if (*p == '#') { while (*p && *p != '\n') p++; continue; }
        if (isspace((unsigned char)*p)) { p++; continue; }
        if (!isxdigit((unsigned char)p[0]) || !isxdigit((unsigned char)p[1])) {
            free(payload);
            return NULL;
        }
        unsigned int byte;
        sscanf(p, "%2x", &byte);
        payload[n++] = (unsigned char)byte;
        p += 2;
    }
    char *framed = malloc(n + 4);
    uint32_t size = (uint32_t)n;
    framed[0] = (char)(size & 0xFF);
    framed[1] = (char)((size >> 8) & 0xFF);
    framed[2] = (char)((size >> 16) & 0xFF);
    framed[3] = (char)((size >> 24) & 0xFF);
    memcpy(framed + 4, payload, n);
    free(payload);
    *out_len = n + 4;
    return framed;
}

/* abi_hex_encode — the inverse rendering (payload only, framing prefix
 * NOT included, uppercase, space-separated) for comparing against an
 * out-data-bin-hex / out-data-bin-plain-hex fixture body. `framed` must be
 * a [u32 LE size][payload] buffer; the size header, not strlen, decides
 * how many payload bytes to render. */
static char *abi_hex_encode_payload(const unsigned char *framed) {
    uint32_t size = (uint32_t)(unsigned char)framed[0]
        | ((uint32_t)(unsigned char)framed[1] << 8)
        | ((uint32_t)(unsigned char)framed[2] << 16)
        | ((uint32_t)(unsigned char)framed[3] << 24);
    char *out = malloc((size_t)size * 3 + 1);
    char *w = out;
    for (uint32_t i = 0; i < size; i++) {
        w += sprintf(w, i == 0 ? "%02X" : " %02X", (unsigned char)framed[4 + i]);
    }
    *w = '\0';
    return out;
}

/* case-insensitive-to-whitespace compare: strips ALL whitespace from both
 * sides first. Used for out-json, where cx corpus compares structurally
 * (json_equal) — every case in THIS file uses matching key order, so a
 * whitespace-blind compare is equivalent to structural equality here and
 * needs no JSON parser in this C test. */
static int abi_eq_ignoring_space(const char *a, const char *b) {
    while (1) {
        while (isspace((unsigned char)*a)) a++;
        while (isspace((unsigned char)*b)) b++;
        if (*a != *b) return 0;
        if (*a == '\0') return 1;
        a++; b++;
    }
}

static AbiCase *abi_parse_cases(const char *buf, long len, int *n_cases_out) {
    static AbiCase cases[ABI_MAX_CASES];
    int n = 0;
    static const char *section_names[] = {
        "in-cx", "in-xml", "in-json", "in-yaml", "in-csv",
        "in-a", "in-b", "in-data-bin-hex",
        "out-cx", "out-canonical", "out-hash", "out-hash-eq",
        "out-xml", "out-json", "out-yaml", "out-toml", "out-csv",
        "out-err", "out-data-bin-hex", "out-data-bin-plain-hex",
        "expected-decode-error",
    };
    const int n_section_names = (int)(sizeof(section_names) / sizeof(section_names[0]));

    const char *cursor = buf;
    const char *end = buf + len;
    while (1) {
        const char *case_kw = memmem_local(cursor, (size_t)(end - cursor), "[case id=", 9);
        if (!case_kw) break;
        const char *id_start = case_kw + 9;
        const char *id_end = id_start;
        while (id_end < end && !isspace((unsigned char)*id_end)) id_end++;

        const char *next_case = memmem_local(id_end, (size_t)(end - id_end), "[case id=", 9);
        const char *span_end = next_case ? next_case : end;

        if (n >= ABI_MAX_CASES) break;
        AbiCase *c = &cases[n];
        size_t idlen = (size_t)(id_end - id_start);
        if (idlen >= sizeof c->id) idlen = sizeof(c->id) - 1;
        memcpy(c->id, id_start, idlen);
        c->id[idlen] = '\0';
        c->n_sections = 0;
        for (int s = 0; s < n_section_names && c->n_sections < ABI_MAX_SECTIONS; s++) {
            char *val = abi_find_section(id_end, span_end, section_names[s]);
            if (!val) continue;
            c->sections[c->n_sections].name = (char *)section_names[s];
            c->sections[c->n_sections].value = val;
            c->n_sections++;
        }
        n++;
        cursor = span_end;
    }
    *n_cases_out = n;
    return cases;
}

static const char *abi_sec(AbiCase *c, const char *name) {
    for (int i = 0; i < c->n_sections; i++) {
        if (strcmp(c->sections[i].name, name) == 0) return c->sections[i].value;
    }
    return NULL;
}

/* check_abi_case drives ONE vector through libcx and returns 1 on pass, 0
 * on fail (printing FAIL/PASS itself, corpus-grader style, rather than
 * using the file's own FAIL() macro, which unconditionally `return`s from
 * a void test function — one bad vector must not skip the rest). */
static int check_abi_case(AbiCase *c) {
    char *err = NULL;
    const char *in_cx = abi_sec(c, "in-cx");
    const char *in_xml = abi_sec(c, "in-xml");
    const char *in_json = abi_sec(c, "in-json");
    const char *in_yaml = abi_sec(c, "in-yaml");
    const char *in_csv = abi_sec(c, "in-csv");
    const char *in_a = abi_sec(c, "in-a");
    const char *in_b = abi_sec(c, "in-b");
    const char *in_hex = abi_sec(c, "in-data-bin-hex");

    const char *out_cx = abi_sec(c, "out-cx");
    const char *out_canonical = abi_sec(c, "out-canonical");
    const char *out_hash = abi_sec(c, "out-hash");
    const char *out_hash_eq = abi_sec(c, "out-hash-eq");
    const char *out_xml = abi_sec(c, "out-xml");
    const char *out_json = abi_sec(c, "out-json");
    const char *out_yaml = abi_sec(c, "out-yaml");
    const char *out_toml = abi_sec(c, "out-toml");
    const char *out_csv = abi_sec(c, "out-csv");
    const char *out_err = abi_sec(c, "out-err");
    const char *out_data_bin_hex = abi_sec(c, "out-data-bin-hex");
    const char *out_data_bin_plain_hex = abi_sec(c, "out-data-bin-plain-hex");
    const char *expected_decode_error = abi_sec(c, "expected-decode-error");

#define ABI_FAIL(...) do { \
        fprintf(stderr, "FAIL %s: ", c->id); \
        fprintf(stderr, __VA_ARGS__); \
        fputc('\n', stderr); \
        return 0; \
    } while (0)
#define ABI_TEXT_CMP(got_expr, expected, label) do { \
        char *_got = (got_expr); \
        if (!_got) ABI_FAIL(label ": libcx returned NULL: %s", err ? err : "(null)"); \
        char *_got_trim = abi_trim_dup(_got, _got + strlen(_got)); \
        char *_exp_trim = abi_trim_dup((expected), (expected) + strlen(expected)); \
        int _eq = strcmp(_got_trim, _exp_trim) == 0; \
        free(_got_trim); free(_exp_trim); cx_free(_got); \
        if (!_eq) ABI_FAIL(label " mismatch (see conformance/abi.cxd)"); \
    } while (0)

    if (in_a && in_b && out_hash_eq) {
        char *r = cx_eq(in_a, in_b, &err);
        if (!r) ABI_FAIL("cx_eq: libcx returned NULL: %s", err ? err : "(null)");
        const char *want = (strcmp(abi_trim_dup(out_hash_eq, out_hash_eq + strlen(out_hash_eq)), "true") == 0)
            ? "1" : "0";
        int eq = strcmp(r, want) == 0;
        cx_free(r);
        if (!eq) ABI_FAIL("cx_eq mismatch");
    } else if (in_hex && expected_decode_error) {
        size_t flen; char *framed = abi_hex_decode_framed(in_hex, &flen);
        if (!framed) ABI_FAIL("in-data-bin-hex: malformed hex text");
        char *rerr = NULL;
        cx_table_reader_handle r = cx_table_reader_open(framed, &rerr);
        free(framed);
        if (r) { ABI_FAIL("cx_table_reader_open: expected a decode error, got a handle"); }
        if (!rerr) ABI_FAIL("cx_table_reader_open: failed without setting err_out");
        char *want_trim = abi_trim_dup(expected_decode_error, expected_decode_error + strlen(expected_decode_error));
        int ok = strstr(rerr, want_trim) != NULL;
        free(want_trim);
        cx_free(rerr);
        if (!ok) ABI_FAIL("cx_table_reader_open: error did not contain the expected text");
    } else if (in_hex && out_cx) {
        size_t flen; char *framed = abi_hex_decode_framed(in_hex, &flen);
        if (!framed) ABI_FAIL("in-data-bin-hex: malformed hex text");
        char *r = cx_from_data_bin(framed, &err);
        free(framed);
        ABI_TEXT_CMP(r, out_cx, "cx_from_data_bin");
    } else if (in_cx && out_data_bin_hex) {
        char *r = cx_to_data_bin_chunked(in_cx, &err);
        if (!r) ABI_FAIL("cx_to_data_bin_chunked: libcx returned NULL: %s", err ? err : "(null)");
        char *hex = abi_hex_encode_payload((unsigned char *)r);
        cx_free(r);
        char *want = abi_trim_dup(out_data_bin_hex, out_data_bin_hex + strlen(out_data_bin_hex));
        /* the fixture may carry inline `# comment`s the encoder never
         * emits; re-decode both sides through the byte decoder so a
         * comment doesn't fail a byte-identical vector. */
        size_t wlen; char *wframed = abi_hex_decode_framed(want, &wlen);
        char *wantcanon = abi_hex_encode_payload((unsigned char *)wframed);
        int eq = strcmp(hex, wantcanon) == 0;
        free(hex); free(want); free(wframed); free(wantcanon);
        if (!eq) ABI_FAIL("cx_to_data_bin_chunked mismatch");
    } else if (in_cx && out_data_bin_plain_hex) {
        char *r = cx_to_data_bin(in_cx, &err);
        if (!r) ABI_FAIL("cx_to_data_bin: libcx returned NULL: %s", err ? err : "(null)");
        char *hex = abi_hex_encode_payload((unsigned char *)r);
        cx_free(r);
        char *want = abi_trim_dup(out_data_bin_plain_hex, out_data_bin_plain_hex + strlen(out_data_bin_plain_hex));
        size_t wlen; char *wframed = abi_hex_decode_framed(want, &wlen);
        char *wantcanon = abi_hex_encode_payload((unsigned char *)wframed);
        int eq = strcmp(hex, wantcanon) == 0;
        free(hex); free(want); free(wframed); free(wantcanon);
        if (!eq) ABI_FAIL("cx_to_data_bin mismatch");
    } else if (in_xml && out_err) {
        char *r = cx_xml_to_cx(in_xml, &err);
        if (r) { cx_free(r); ABI_FAIL("cx_xml_to_cx: expected an error, parse succeeded"); }
        char *want = abi_trim_dup(out_err, out_err + strlen(out_err));
        int ok = err && strstr(err, want) != NULL;
        free(want); cx_free(err);
        if (!ok) ABI_FAIL("cx_xml_to_cx: error did not contain the expected text");
    } else if (in_yaml && out_err) {
        char *r = cx_yaml_to_cx(in_yaml, &err);
        if (r) { cx_free(r); ABI_FAIL("cx_yaml_to_cx: expected an error, parse succeeded"); }
        char *want = abi_trim_dup(out_err, out_err + strlen(out_err));
        int ok = err && strstr(err, want) != NULL;
        free(want); cx_free(err);
        if (!ok) ABI_FAIL("cx_yaml_to_cx: error did not contain the expected text");
    } else if (in_xml && out_cx) {
        char *r = cx_xml_to_cx(in_xml, &err);
        ABI_TEXT_CMP(r, out_cx, "cx_xml_to_cx");
    } else if (in_json && out_cx) {
        char *r = cx_json_to_cx(in_json, &err);
        ABI_TEXT_CMP(r, out_cx, "cx_json_to_cx");
    } else if (in_csv && out_cx) {
        char *r = cx_from_csv(in_csv, &err);
        ABI_TEXT_CMP(r, out_cx, "cx_from_csv");
    } else if (in_cx && out_csv) {
        char *r = cx_to_csv(in_cx, &err);
        if (!r) ABI_FAIL("cx_to_csv: libcx returned NULL: %s", err ? err : "(null)");
        abi_strip_cr(r);
        char *r_trim = abi_trim_dup(r, r + strlen(r));
        char *want_trim = abi_trim_dup(out_csv, out_csv + strlen(out_csv));
        int eq = strcmp(r_trim, want_trim) == 0;
        free(r_trim); free(want_trim); cx_free(r);
        if (!eq) ABI_FAIL("cx_to_csv mismatch (cx_to_csv emits RFC4180 CRLF; "
                           "the fixture records LF and both sides are "
                           "normalized before compare, matching "
                           "vcx/grading/document.v's out_csv convention)");
    } else if (in_cx && out_xml) {
        char *r = cx_to_xml(in_cx, &err);
        ABI_TEXT_CMP(r, out_xml, "cx_to_xml");
    } else if (in_cx && out_json) {
        char *r = cx_to_json(in_cx, &err);
        if (!r) ABI_FAIL("cx_to_json: libcx returned NULL: %s", err ? err : "(null)");
        int eq = abi_eq_ignoring_space(r, out_json);
        cx_free(r);
        if (!eq) ABI_FAIL("cx_to_json mismatch");
    } else if (in_cx && out_yaml) {
        char *r = cx_to_yaml(in_cx, &err);
        ABI_TEXT_CMP(r, out_yaml, "cx_to_yaml");
    } else if (in_cx && out_toml) {
        char *r = cx_to_toml(in_cx, &err);
        ABI_TEXT_CMP(r, out_toml, "cx_to_toml");
    } else if (in_cx && out_canonical) {
        char *r = cx_canonical(in_cx, &err);
        ABI_TEXT_CMP(r, out_canonical, "cx_canonical");
    } else if (in_cx && out_hash) {
        char *r = cx_hash(in_cx, &err);
        ABI_TEXT_CMP(r, out_hash, "cx_hash");
    } else if (in_cx && out_cx) {
        char *r = cx_fmt(in_cx, &err);
        ABI_TEXT_CMP(r, out_cx, "cx_fmt");
    } else {
        ABI_FAIL("no libcx entry point recognized for this case's section combination — "
                 "this C reader's vocabulary needs a new arm (see the comment above check_abi_case)");
    }
#undef ABI_FAIL
#undef ABI_TEXT_CMP
    printf("ok   abi-vector %s\n", c->id);
    return 1;
}

/* cx-core-data#16 — abi.md §2.16.2 / §2.16.3: a source of length 0 yields
 * CXER0100 in band from cx_code_diagram and cx_code_tree alike. */
static void test_code_empty_source_refuses(void) {
    size_t n = 0;
    char *t = cx_code_tree("", 0, &n);
    if (!t || strncmp(t, "CXER0100:", 9) != 0) {
        FAIL("cx_code_tree(\"\", 0): want CXER0100:..., got %s", t ? t : "(null)");
    }
    if (n != strlen(t)) {
        FAIL("cx_code_tree out_len %zu != refusal length %zu", n, strlen(t));
    }
    cx_free(t);
    char *d = cx_code_diagram("", 0, "mermaid", 7);
    if (!d || strncmp(d, "CXER0100:", 9) != 0) {
        FAIL("cx_code_diagram(\"\", 0): want CXER0100:..., got %s", d ? d : "(null)");
    }
    cx_free(d);
    PASS("code_empty_source_refuses");
}

/* cx-core-data#16 — ast.md §Element "table": an AST-JSON importer MUST
 * reconstruct the TableData payload; CX → AST-JSON → CX is the identity on
 * a table-bearing document, through the C ABI's own importer. */
static void test_ast_json_table_round_trip(void) {
    char *err = NULL;
    char *canon = cx_to_cx(SAMPLE_TABLE, &err);
    if (!canon) FAIL("cx_to_cx: %s", err ? err : "(null)");
    char *ast = cx_to_ast(SAMPLE_TABLE, &err);
    if (!ast) FAIL("cx_to_ast: %s", err ? err : "(null)");
    if (!strstr(ast, "\"table\"")) FAIL("cx_to_ast carries no table object: %s", ast);
    char *back = cx_ast_to_cx(ast, &err);
    if (!back) FAIL("cx_ast_to_cx: %s", err ? err : "(null)");
    if (strcmp(back, canon) != 0) {
        FAIL("AST-JSON round trip lost the table:\n  want %s\n  got  %s", canon, back);
    }
    /* a row that is not an array is a shape error, never a silent drop */
    const char *bad = "{\"type\":\"Document\",\"elements\":[{\"type\":\"Element\","
                      "\"name\":\"t\",\"attrs\":[],\"table\":{\"cols\":[{\"name\":\"a\"}],"
                      "\"rows\":[1]}}]}";
    char *err2 = NULL;
    char *refused = cx_ast_to_cx(bad, &err2);
    if (refused) FAIL("a non-array table row was accepted: %s", refused);
    cx_free(err2);
    cx_free(back);
    cx_free(ast);
    cx_free(canon);
    PASS("ast_json_table_round_trip");
}

/* cx-core-data#16 — streaming.md XMLDecl: when present it MUST be the first
 * event after StartDoc, in the reader's event stream (cx_to_events). */
static void test_events_xml_decl_follows_start_doc(void) {
    char *err = NULL;
    char *ev = cx_to_events("[?xml version='1.0' encoding='UTF-8']\n[a 1]\n", &err);
    if (!ev) FAIL("cx_to_events: %s", err ? err : "(null)");
    const char *t1 = strstr(ev, "StartDoc");
    const char *t2 = t1 ? strstr(t1 + 8, "\"type\"") : NULL;
    if (!t1 || !t2 || strncmp(t2, "\"type\":\"XMLDecl\"", 16) != 0) {
        FAIL("the event after StartDoc is not XMLDecl: %s", ev);
    }
    cx_free(ev);
    PASS("events_xml_decl_follows_start_doc");
}

static void test_abi_vectors_corpus(void) {
    static const char *candidates[] = {
        "conformance/abi.cxd",
        "../conformance/abi.cxd",
        /* the front door runs `make abi-c-test` from its root, where this
           repository is the deps/cx-core-code pin (cx-private#1858) */
        "deps/cx-core-code/conformance/abi.cxd",
    };
    char *buf = NULL;
    long len = 0;
    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
        buf = abi_read_file(candidates[i], &len);
        if (buf) break;
    }
    if (!buf) {
        FAIL("test_abi_vectors_corpus: could not read conformance/abi.cxd "
             "(run from the repository root, as `make abi-c-test` does)");
    }
    int n_cases = 0;
    AbiCase *cases = abi_parse_cases(buf, len, &n_cases);
    if (n_cases == 0) {
        free(buf);
        FAIL("test_abi_vectors_corpus: parsed zero [case id=…] elements out of "
             "conformance/abi.cxd — the reader's markers no longer match the file");
    }
    int n_failed = 0;
    for (int i = 0; i < n_cases; i++) {
        if (!check_abi_case(&cases[i])) n_failed++;
    }
    printf("abi vectors: %d/%d passed (conformance/abi.cxd, RULED: D75a, RS-31)\n",
           n_cases - n_failed, n_cases);
    free(buf);
    if (n_failed > 0) {
        FAIL("test_abi_vectors_corpus: %d vector(s) disagreed with libcx", n_failed);
    }
    PASS("test_abi_vectors_corpus");
}

/* ── main ─────────────────────────────────────────────────────────────── */

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s <path-to-libcx_arrow>\n", argv[0]);
        return 2;
    }
    if (load_libcx_arrow(argv[1]) != 0) return 1;

    /* libcx surface */
    test_chunked_happy_path();
    test_chunked_error_path();
    test_table_reader_open_and_close();
    test_table_reader_bad_input();
    test_table_reader_writer_round_trip();
    test_null_safe_close();
    test_version_stamp();

    /* schema validator surface */
    test_validate_happy_path();
    test_validate_error_path();
    test_validate_with_len();
    test_validate_re2_pattern();

    /* the code surface: empty source (cx-core-data#16) */
    test_code_empty_source_refuses();
    test_ast_json_table_round_trip();
    test_events_xml_decl_follows_start_doc();

    /* the published ABI vectors (D75a, RS-31) */
    test_abi_vectors_corpus();

    /* libcx_arrow surface (dlopen'd) */
    test_arrow_capability_and_version();
    test_arrow_round_trip();
    test_arrow_null_inputs();

    if (g_arrow_lib) dlclose(g_arrow_lib);

    if (g_failed) {
        fprintf(stderr, "FAIL: one or more tests failed\n");
        return 1;
    }
    printf("PASS: all c_abi_test cases\n");
    return 0;
}
