// libcx RE2 shim — C-callable wrapper around C++ re2::RE2.
// See re2_shim.h for the contract.

#include "re2_shim.h"
#include <re2/re2.h>
// The one-pass machine (cx_re2_match_at_first) is RE2's own internal
// re2::Prog::SearchOnePass, reached through the vendored RE2's headers (every
// build compiles the shim with -I<third_party/re2>: the cx-core-data Makefile,
// cx-core-code's vcx/Makefile and scripts/wasm/build_libcx_wasm.sh).
#include "re2/prog.h"
#include "re2/regexp.h"
#include <cstdlib>
#include <cstring>
#include <string>
#include <map>
#include <mutex>
#include <vector>

extern "C" {

struct cx_re2 {
    re2::RE2 *re;
    // The pattern's whole program, for the anchored one-pass search in
    // cx_re2_match_at_first; built on the first anchored search over more
    // than kOnePassDirectMin bytes, kept only when RE2 can one-pass it.
    std::once_flag onepass_once;
    re2::Regexp *onepass_regexp = nullptr;
    re2::Prog *onepass_prog = nullptr;
};

cx_re2 *cx_re2_compile(const char *pattern) {
    if (!pattern) return nullptr;
    re2::RE2::Options opts;
    opts.set_log_errors(false);
    re2::RE2 *re = new re2::RE2(pattern, opts);
    if (!re->ok()) {
        delete re;
        return nullptr;
    }
    cx_re2 *h = new cx_re2;
    h->re = re;
    return h;
}

int cx_re2_full_match(cx_re2 *re, const char *text, uint64_t text_len) {
    if (!re || !re->re || !text) return 0;
    re2::StringPiece sp(text, static_cast<size_t>(text_len));
    return re2::RE2::FullMatch(sp, *re->re) ? 1 : 0;
}

int cx_re2_partial_match(cx_re2 *re, const char *text, uint64_t text_len) {
    if (!re || !re->re || !text) return 0;
    re2::StringPiece sp(text, static_cast<size_t>(text_len));
    return re2::RE2::PartialMatch(sp, *re->re) ? 1 : 0;
}

int cx_re2_find(cx_re2 *re, const char *text, uint64_t text_len,
                uint64_t start_offset,
                uint64_t *out_start, uint64_t *out_end) {
    if (!re || !re->re || !text || !out_start || !out_end) return 0;
    if (start_offset > text_len) return 0;
    re2::StringPiece sp(text + start_offset,
                        static_cast<size_t>(text_len - start_offset));
    re2::StringPiece match;
    if (!re->re->Match(sp, 0, sp.size(), re2::RE2::UNANCHORED, &match, 1)) {
        return 0;
    }
    *out_start = start_offset + (match.data() - sp.data());
    *out_end = *out_start + match.size();
    return 1;
}

char *cx_re2_replace_all(cx_re2 *re, const char *text, uint64_t text_len,
                         const char *replacement, uint64_t replacement_len) {
    if (!re || !re->re || !text || !replacement) return nullptr;
    std::string out(text, static_cast<size_t>(text_len));
    re2::StringPiece rep(replacement, static_cast<size_t>(replacement_len));
    re2::RE2::GlobalReplace(&out, *re->re, rep);
    char *buf = static_cast<char *>(std::malloc(out.size() + 1));
    if (!buf) return nullptr;
    std::memcpy(buf, out.data(), out.size());
    buf[out.size()] = '\0';
    return buf;
}

void cx_re2_free_string(char *s) {
    if (s) std::free(s);
}

// ── cx-stdlib/re full surface ────────────────────────────────────────────

cx_re2 *cx_re2_compile_opts(const char *pattern, int case_insensitive,
                            int multiline, int dotall, int literal,
                            int longest_match) {
    if (!pattern) return nullptr;
    re2::RE2::Options opts;
    opts.set_log_errors(false);
    if (case_insensitive) opts.set_case_sensitive(false);
    if (dotall) opts.set_dot_nl(true);
    if (literal) opts.set_literal(true);
    // re.md §4.1 `longest-match` (cx-private#1870 §4): RE2's
    // leftmost-longest (POSIX egrep) matching instead of leftmost-first.
    if (longest_match) opts.set_longest_match(true);
    // RE2's `^`/`$` are text anchors by default; multiline makes them
    // match at internal line boundaries. The Options have no direct
    // multiline knob — set_one_line(false) is the default and (?m) is the
    // portable enable — so for multiline we set never-capture off and rely
    // on the V layer prepending (?m). When literal is set, anchors are not
    // metacharacters, so multiline is a no-op there.
    (void)multiline;
    re2::RE2 *re = new re2::RE2(pattern, opts);
    if (!re->ok()) {
        delete re;
        return nullptr;
    }
    cx_re2 *h = new cx_re2;
    h->re = re;
    return h;
}

int cx_re2_num_groups(cx_re2 *re) {
    if (!re || !re->re) return -1;
    return re->re->NumberOfCapturingGroups();
}

char *cx_re2_group_names(cx_re2 *re) {
    std::string out;
    if (re && re->re) {
        const std::map<std::string, int> &named =
            re->re->NamedCapturingGroups();
        for (const auto &kv : named) {
            out += kv.first;
            out += '\t';
            out += std::to_string(kv.second);
            out += '\n';
        }
    }
    char *buf = static_cast<char *>(std::malloc(out.size() + 1));
    if (!buf) return nullptr;
    std::memcpy(buf, out.data(), out.size());
    buf[out.size()] = '\0';
    return buf;
}

// cx_re2_match_spans runs one RE2::Match with `anchor` and writes the group
// spans; the StringPiece buffer sits on the stack for up to 16 groups (the
// find-all hot path pays no heap allocation per match, cx-core-data#68).
static int cx_re2_match_spans(cx_re2 *re, const char *text, uint64_t text_len,
                              uint64_t startpos, re2::RE2::Anchor anchor,
                              int64_t *out_starts, int64_t *out_ends,
                              int max_groups) {
    re2::StringPiece full(text, static_cast<size_t>(text_len));
    re2::StringPiece stack_subs[16];
    std::vector<re2::StringPiece> heap_subs;
    re2::StringPiece *subs = stack_subs;
    if (max_groups > 16) {
        heap_subs.resize(static_cast<size_t>(max_groups));
        subs = heap_subs.data();
    }
    bool ok = re->re->Match(full, static_cast<size_t>(startpos),
                            static_cast<size_t>(text_len), anchor, subs,
                            max_groups);
    if (!ok) return 0;
    for (int i = 0; i < max_groups; i++) {
        if (subs[i].data() == nullptr) {
            out_starts[i] = -1;
            out_ends[i] = -1;
        } else {
            int64_t st = static_cast<int64_t>(subs[i].data() - full.data());
            out_starts[i] = st;
            out_ends[i] = st + static_cast<int64_t>(subs[i].size());
        }
    }
    return 1;
}

int cx_re2_match_at(cx_re2 *re, const char *text, uint64_t text_len,
                    uint64_t startpos, int64_t *out_starts,
                    int64_t *out_ends, int max_groups) {
    if (!re || !re->re || !text || !out_starts || !out_ends ||
        max_groups <= 0) {
        return 0;
    }
    if (startpos > text_len) return 0;
    return cx_re2_match_spans(re, text, text_len, startpos,
                              re2::RE2::UNANCHORED, out_starts, out_ends,
                              max_groups);
}

// RE2::Match answers an anchored search over a text of more than 4,096 bytes
// in two passes: the DFA finds where the match ends, then the one-pass
// machine (when the pattern is one-pass) walks the match again for the
// groups. For a one-pass pattern the one-pass machine alone gives the same
// answer in one pass — RE2 itself searches that way for a text of 4,096
// bytes or less — so a long anchored search with groups goes straight to it
// (cx-examples#249: reverse-complement's section scan, two passes over 250 MB).
static const uint64_t kOnePassDirectMin = 4096;

static re2::Prog *cx_re2_onepass_prog(cx_re2 *re) {
    std::call_once(re->onepass_once, [re]() {
        const re2::RE2::Options &o = re->re->options();
        re2::RegexpStatus status;
        re2::Regexp *rx = re2::Regexp::Parse(
            re->re->pattern(),
            static_cast<re2::Regexp::ParseFlags>(o.ParseFlags()), &status);
        if (rx == nullptr) return;
        re2::Prog *prog = rx->CompileToProg(o.max_mem() * 2 / 3);
        if (prog == nullptr || !prog->IsOnePass()) {
            delete prog;
            rx->Decref();
            return;
        }
        // The pattern's required literal prefix (seen through its groups),
        // when it has one: no match can begin before its first occurrence
        // (cx_re2_onepass_prefix_spans; RE2's own unanchored DFA skips
        // ahead by it the same way).
        std::string prefix;
        bool prefix_foldcase = false;
        if (rx->RequiredPrefixForAccel(&prefix, &prefix_foldcase)) {
            prog->ConfigurePrefixAccel(prefix, prefix_foldcase);
        }
        re->onepass_regexp = rx;
        re->onepass_prog = prog;
    });
    return re->onepass_prog;
}

// cx_re2_onepass_spans: the anchored one-pass search at startpos (the full
// buffer is the context, so ^ / \b / $ see the real text). Returns 1 on a
// match with the group spans written, 0 on a miss, -1 when this pattern or
// this call cannot take the one-pass machine (the caller searches as before).
static int cx_re2_onepass_spans(cx_re2 *re, const char *text,
                                uint64_t text_len, uint64_t startpos,
                                int64_t *out_starts, int64_t *out_ends,
                                int max_groups) {
    if (max_groups < 2 || max_groups > re2::Prog::kMaxOnePassCapture ||
        text_len - startpos <= kOnePassDirectMin) {
        return -1;
    }
    re2::Prog *prog = cx_re2_onepass_prog(re);
    if (prog == nullptr) return -1;
    re2::StringPiece context(text, static_cast<size_t>(text_len));
    re2::StringPiece sub(text + startpos,
                         static_cast<size_t>(text_len - startpos));
    re2::StringPiece subs[re2::Prog::kMaxOnePassCapture];
    re2::Prog::MatchKind kind = re->re->options().longest_match()
                                    ? re2::Prog::kLongestMatch
                                    : re2::Prog::kFirstMatch;
    if (!prog->SearchOnePass(sub, context, re2::Prog::kAnchored, kind, subs,
                             max_groups)) {
        return 0;
    }
    for (int i = 0; i < max_groups; i++) {
        if (subs[i].data() == nullptr) {
            out_starts[i] = -1;
            out_ends[i] = -1;
        } else {
            int64_t st = static_cast<int64_t>(subs[i].data() - context.data());
            out_starts[i] = st;
            out_ends[i] = st + static_cast<int64_t>(subs[i].size());
        }
    }
    return 1;
}

// cx_re2_onepass_prefix_spans: the unanchored search of a one-pass pattern
// that begins with a literal (RE2's required prefix, through its groups) —
// every match begins with it, so the leftmost match starts at its first
// occurrence at or after startpos when one starts there at all, and the
// one-pass machine anchored at that byte finds it in one walk (RE2::Match
// runs the DFA forward to the match end, then walks the match again for the
// groups: two passes over reverse-complement's first section, 50 MB).
// Returns 1 on a match there, 0 when no byte at or after startpos can begin
// a match (no occurrence: the unanchored answer is no match), -1 when this
// pattern or call cannot take it or the match does not start at the first
// occurrence (the caller searches as before: one extra walk at most, so the
// search stays linear).
static int cx_re2_onepass_prefix_spans(cx_re2 *re, const char *text,
                                       uint64_t text_len, uint64_t startpos,
                                       int64_t *out_starts, int64_t *out_ends,
                                       int max_groups) {
    if (max_groups < 2 || max_groups > re2::Prog::kMaxOnePassCapture ||
        text_len - startpos <= kOnePassDirectMin) {
        return -1;
    }
    re2::Prog *prog = cx_re2_onepass_prog(re);
    if (prog == nullptr || !prog->can_prefix_accel()) return -1;
    const char *p = static_cast<const char *>(prog->PrefixAccel(
        text + startpos, static_cast<size_t>(text_len - startpos)));
    if (p == nullptr) return 0;
    int r = cx_re2_onepass_spans(re, text, text_len,
                                 static_cast<uint64_t>(p - text), out_starts,
                                 out_ends, max_groups);
    return r == 1 ? 1 : -1;
}

int cx_re2_match_at_first(cx_re2 *re, const char *text, uint64_t text_len,
                          uint64_t startpos, int anchored_first,
                          int64_t *out_starts, int64_t *out_ends,
                          int max_groups) {
    if (!re || !re->re || !text || !out_starts || !out_ends ||
        max_groups <= 0) {
        return 0;
    }
    if (startpos > text_len) return 0;
    // A match that starts AT startpos is the leftmost one at or after it,
    // and RE2 picks the same one among those starting there (leftmost-first
    // or leftmost-longest alike) — so an anchored hit is the unanchored
    // answer, found with the forward pass alone (no reverse DFA for the
    // start). A miss falls back to the unanchored search.
    if (anchored_first) {
        int r = cx_re2_onepass_spans(re, text, text_len, startpos, out_starts,
                                     out_ends, max_groups);
        if (r == 1) return 1;
        if (r < 0 &&
            cx_re2_match_spans(re, text, text_len, startpos,
                               re2::RE2::ANCHOR_START, out_starts, out_ends,
                               max_groups)) {
            return 1;
        }
    }
    if (!anchored_first) {
        int r = cx_re2_onepass_prefix_spans(re, text, text_len, startpos,
                                            out_starts, out_ends, max_groups);
        if (r >= 0) return r;
    }
    return cx_re2_match_spans(re, text, text_len, startpos,
                              re2::RE2::UNANCHORED, out_starts, out_ends,
                              max_groups);
}

char *cx_re2_quote_meta(const char *s, uint64_t s_len) {
    std::string in(s ? s : "", static_cast<size_t>(s ? s_len : 0));
    std::string quoted = re2::RE2::QuoteMeta(in);
    char *buf = static_cast<char *>(std::malloc(quoted.size() + 1));
    if (!buf) return nullptr;
    std::memcpy(buf, quoted.data(), quoted.size());
    buf[quoted.size()] = '\0';
    return buf;
}

void cx_re2_destroy(cx_re2 *re) {
    if (!re) return;
    delete re->onepass_prog;
    if (re->onepass_regexp) re->onepass_regexp->Decref();
    delete re->re;
    delete re;
}

const char *cx_re2_version(void) {
    // RE2 doesn't ship a version macro; the package version is the
    // Homebrew/apt label. Diagnostic-only — bindings call this at
    // load time for the trace log.
    return "re2-system";
}

} // extern "C"
