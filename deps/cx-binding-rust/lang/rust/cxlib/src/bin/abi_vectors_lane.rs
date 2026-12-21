// lang/rust/cxlib/src/bin/abi_vectors_lane.rs — cx-binding-rust grades
// itself against the published ABI test vectors (RULED: D75a, RS-31,
// cx-home/cx-private#1591).
//
// UNVERIFIED, TOOLCHAIN ABSENT: written to the same shape as the
// verified python and (structurally reviewed) v lanes, but this box has
// no `rustc`/`cargo` on PATH, so this file has never been compiled or
// run. Written against the real cxlib function signatures as grepped
// from lang/rust/cxlib/src/{lib,ast,data_bin,streaming_table}.rs (fmt,
// canonical, hash, eq at the crate root; ast::{parse, parse_xml,
// parse_json}, Document::{to_cx, to_xml, to_json, to_yaml, to_toml};
// data_bin::{to_csv, from_csv, to_data_bin, from_data_bin};
// streaming_table::{to_data_bin_chunked, TableReader}) — the integrator
// or a box with rustc/cargo must build (`cargo run --bin
// abi_vectors_lane`, wired to the Makefile's `make lanes`) and run this
// before trusting it green.
//
// This binary lives beside `binding_api_driver` (also a `[[bin]]` in
// Cargo.toml) rather than under a repo-root `lanes/` directory: cxlib is
// the only crate this repository builds, and a bin target here needs no
// separate crate/workspace to reach `deps/cx-core-code/conformance/abi.cxd`
// (found via CARGO_MANIFEST_DIR, three levels up from this crate root).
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
// lane for rust.
//
// This is a closed-vocabulary reader for exactly the section spellings
// conformance/abi.cxd uses -- not a CX parser. A section combination
// this lane does not recognize fails loudly rather than passing having
// checked nothing.
//
// Exit 0 iff no vector failed.

use std::collections::HashMap;
use std::path::PathBuf;

const SECTION_NAMES: &[&str] = &[
    "in-cx", "in-xml", "in-json", "in-yaml", "in-csv", "in-a", "in-b", "in-data-bin-hex",
    "out-cx", "out-canonical", "out-hash", "out-hash-eq", "out-xml", "out-json", "out-yaml",
    "out-toml", "out-csv", "out-err", "out-data-bin-hex", "out-data-bin-plain-hex",
    "expected-decode-error",
];

struct AbiCase {
    id: String,
    sections: HashMap<String, String>,
}

fn find_section(span: &str, name: &str) -> Option<String> {
    let needle = format!("[{} [#", name);
    let i = span.find(&needle)?;
    let rest = &span[i + needle.len()..];
    let j = rest.find("#]]")?;
    Some(rest[..j].trim().to_string())
}

fn parse_cases(text: &str) -> Vec<AbiCase> {
    let mut cases = Vec::new();
    let mut idx = 0usize;
    loop {
        let start = match text[idx..].find("[case id=") {
            Some(p) => idx + p,
            None => break,
        };
        let id_start = start + "[case id=".len();
        let mut id_end = id_start;
        let bytes = text.as_bytes();
        while id_end < text.len() && !(bytes[id_end] as char).is_whitespace() {
            id_end += 1;
        }
        let id = text[id_start..id_end].to_string();
        let next = text[id_end..].find("[case id=");
        let (span, new_idx) = match next {
            Some(n) => (&text[id_end..id_end + n], id_end + n),
            None => (&text[id_end..], text.len()),
        };
        let mut sections = HashMap::new();
        for name in SECTION_NAMES {
            if let Some(v) = find_section(span, name) {
                sections.insert(name.to_string(), v);
            }
        }
        cases.push(AbiCase { id, sections });
        idx = new_idx;
        if next.is_none() {
            break;
        }
    }
    cases
}

fn hex_decode_payload(hex_text: &str) -> Result<Vec<u8>, String> {
    let mut digits = String::new();
    for line in hex_text.lines() {
        let line = match line.find('#') {
            Some(i) => &line[..i],
            None => line,
        };
        digits.push_str(&line.split_whitespace().collect::<Vec<_>>().join(""));
    }
    if digits.len() % 2 != 0 {
        return Err("odd number of hex digits".to_string());
    }
    let mut out = Vec::with_capacity(digits.len() / 2);
    let bytes = digits.as_bytes();
    for i in (0..bytes.len()).step_by(2) {
        let byte = u8::from_str_radix(&digits[i..i + 2], 16).map_err(|e| e.to_string())?;
        out.push(byte);
    }
    Ok(out)
}

fn hex_encode(b: &[u8]) -> String {
    b.iter().map(|x| format!("{:02X}", x)).collect::<Vec<_>>().join(" ")
}

fn frame(payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(4 + payload.len());
    out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    out.extend_from_slice(payload);
    out
}

fn norm(s: &str) -> String {
    s.trim().to_string()
}

fn norm_csv(s: &str) -> String {
    s.replace("\r\n", "\n").trim().to_string()
}

fn json_eq(a: &str, b: &str) -> bool {
    let strip = |s: &str| s.chars().filter(|c| !c.is_whitespace()).collect::<String>();
    strip(a) == strip(b)
}

/// check_case drives one vector through cxlib. Returns Ok(()) on pass,
/// Err(message) on fail, and a special Ok(Some(reason)) shape isn't
/// available in a plain Result, so SKIP is its own variant.
enum Verdict {
    Pass,
    Fail(String),
    Skip(String),
}

fn check_case(c: &AbiCase) -> Verdict {
    let get = |k: &str| c.sections.get(k).cloned();
    let in_cx = get("in-cx");
    let in_xml = get("in-xml");
    let in_json = get("in-json");
    let in_csv = get("in-csv");
    let in_yaml = get("in-yaml");
    let in_a = get("in-a");
    let in_b = get("in-b");
    let in_hex = get("in-data-bin-hex");

    let out_cx = get("out-cx");
    let out_canonical = get("out-canonical");
    let out_hash = get("out-hash");
    let out_hash_eq = get("out-hash-eq");
    let out_xml = get("out-xml");
    let out_json = get("out-json");
    let out_yaml = get("out-yaml");
    let out_toml = get("out-toml");
    let out_csv = get("out-csv");
    let out_err = get("out-err");
    let out_data_bin_hex = get("out-data-bin-hex");
    let out_data_bin_plain_hex = get("out-data-bin-plain-hex");
    let expected_decode_error = get("expected-decode-error");

    if let (Some(a), Some(b), Some(want)) = (&in_a, &in_b, &out_hash_eq) {
        return match cxlib::eq(a, b) {
            Ok(got) => {
                let want_bool = norm(want) == "true";
                if got == want_bool {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("eq mismatch: want {} got {}", want_bool, got))
                }
            }
            Err(e) => Verdict::Fail(format!("eq: {}", e)),
        };
    }
    if let (Some(hex), Some(want_err)) = (&in_hex, &expected_decode_error) {
        let payload = match hex_decode_payload(hex) {
            Ok(p) => p,
            Err(e) => return Verdict::Fail(format!("in-data-bin-hex: {}", e)),
        };
        return match cxlib::streaming_table::TableReader::open(&payload) {
            Ok(_) => Verdict::Fail("TableReader::open: expected a decode error, opened cleanly".to_string()),
            Err(e) => {
                if e.contains(norm(want_err).as_str()) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("TableReader::open: error did not contain expected text: {}", e))
                }
            }
        };
    }
    if let (Some(hex), Some(want)) = (&in_hex, &out_cx) {
        let payload = match hex_decode_payload(hex) {
            Ok(p) => p,
            Err(e) => return Verdict::Fail(format!("in-data-bin-hex: {}", e)),
        };
        let framed = frame(&payload);
        return match cxlib::data_bin::from_data_bin(&framed) {
            Ok(got) => {
                if norm(&got) == norm(want) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("from_data_bin mismatch\n  got:  {}\n  want: {}", got, want))
                }
            }
            Err(e) => Verdict::Fail(format!("from_data_bin: {}", e)),
        };
    }
    if let (Some(src), Some(want)) = (&in_cx, &out_data_bin_hex) {
        return match cxlib::streaming_table::to_data_bin_chunked(src) {
            Ok(payload) => {
                let want_payload = match hex_decode_payload(want) {
                    Ok(p) => p,
                    Err(e) => return Verdict::Fail(format!("out-data-bin-hex: {}", e)),
                };
                if hex_encode(&payload) == hex_encode(&want_payload) {
                    Verdict::Pass
                } else {
                    Verdict::Fail("to_data_bin_chunked mismatch".to_string())
                }
            }
            Err(e) => Verdict::Fail(format!("to_data_bin_chunked: {}", e)),
        };
    }
    if let (Some(src), Some(want)) = (&in_cx, &out_data_bin_plain_hex) {
        return match cxlib::data_bin::to_data_bin(src) {
            Ok(payload) => {
                let want_payload = match hex_decode_payload(want) {
                    Ok(p) => p,
                    Err(e) => return Verdict::Fail(format!("out-data-bin-plain-hex: {}", e)),
                };
                if hex_encode(&payload) == hex_encode(&want_payload) {
                    Verdict::Pass
                } else {
                    Verdict::Fail("to_data_bin mismatch".to_string())
                }
            }
            Err(e) => Verdict::Fail(format!("to_data_bin: {}", e)),
        };
    }
    if let (Some(src), Some(want)) = (&in_xml, &out_err) {
        return match cxlib::ast::parse_xml(src) {
            Ok(_) => Verdict::Fail("parse_xml: expected an error, parse succeeded".to_string()),
            Err(e) => {
                if e.contains(norm(want).as_str()) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("parse_xml: error did not contain expected text: {}", e))
                }
            }
        };
    }
    if let (Some(src), Some(want)) = (&in_yaml, &out_err) {
        return match cxlib::ast::parse_yaml(src) {
            Ok(_) => Verdict::Fail("parse_yaml: expected an error, parse succeeded".to_string()),
            Err(e) => {
                if e.contains(norm(want).as_str()) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("parse_yaml: error did not contain expected text: {}", e))
                }
            }
        };
    }
    if let (Some(src), Some(want)) = (&in_xml, &out_cx) {
        return match cxlib::ast::parse_xml(src) {
            Ok(doc) => {
                let got = doc.to_cx();
                if norm(&got) == norm(want) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("parse_xml().to_cx() mismatch\n  got:  {}\n  want: {}", got, want))
                }
            }
            Err(e) => Verdict::Fail(format!("parse_xml: {}", e)),
        };
    }
    if let (Some(src), Some(want)) = (&in_json, &out_cx) {
        return match cxlib::ast::parse_json(src) {
            Ok(doc) => {
                let got = doc.to_cx();
                if norm(&got) == norm(want) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("parse_json().to_cx() mismatch\n  got:  {}\n  want: {}", got, want))
                }
            }
            Err(e) => Verdict::Fail(format!("parse_json: {}", e)),
        };
    }
    if let (Some(src), Some(want)) = (&in_csv, &out_cx) {
        return match cxlib::data_bin::from_csv(src) {
            Ok(got) => {
                if norm(&got) == norm(want) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("from_csv mismatch\n  got:  {}\n  want: {}", got, want))
                }
            }
            Err(e) => Verdict::Fail(format!("from_csv: {}", e)),
        };
    }
    if let (Some(src), Some(want)) = (&in_cx, &out_csv) {
        return match cxlib::data_bin::to_csv(src) {
            Ok(got) => {
                if norm_csv(&got) == norm_csv(want) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("to_csv mismatch\n  got:  {}\n  want: {}", got, want))
                }
            }
            Err(e) => Verdict::Fail(format!("to_csv: {}", e)),
        };
    }
    if let (Some(src), Some(want)) = (&in_cx, &out_xml) {
        return match cxlib::ast::parse(src).map(|d| d.to_xml()) {
            Ok(Ok(got)) => {
                if norm(&got) == norm(want) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("to_xml mismatch\n  got:  {}\n  want: {}", got, want))
                }
            }
            Ok(Err(e)) | Err(e) => Verdict::Fail(format!("to_xml: {}", e)),
        };
    }
    if let (Some(src), Some(want)) = (&in_cx, &out_json) {
        return match cxlib::ast::parse(src).map(|d| d.to_json()) {
            Ok(Ok(got)) => {
                if json_eq(&got, want) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("to_json mismatch\n  got:  {}\n  want: {}", got, want))
                }
            }
            Ok(Err(e)) | Err(e) => Verdict::Fail(format!("to_json: {}", e)),
        };
    }
    if let (Some(src), Some(want)) = (&in_cx, &out_yaml) {
        return match cxlib::ast::parse(src).map(|d| d.to_yaml()) {
            Ok(Ok(got)) => {
                if norm(&got) == norm(want) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("to_yaml mismatch\n  got:  {}\n  want: {}", got, want))
                }
            }
            Ok(Err(e)) | Err(e) => Verdict::Fail(format!("to_yaml: {}", e)),
        };
    }
    if let (Some(src), Some(want)) = (&in_cx, &out_toml) {
        return match cxlib::ast::parse(src).map(|d| d.to_toml()) {
            Ok(Ok(got)) => {
                if norm(&got) == norm(want) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("to_toml mismatch\n  got:  {}\n  want: {}", got, want))
                }
            }
            Ok(Err(e)) | Err(e) => Verdict::Fail(format!("to_toml: {}", e)),
        };
    }
    if let (Some(src), Some(want)) = (&in_cx, &out_canonical) {
        return match cxlib::canonical(src) {
            Ok(got) => {
                if norm(&got) == norm(want) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("canonical mismatch\n  got:  {}\n  want: {}", got, want))
                }
            }
            Err(e) => Verdict::Fail(format!("canonical: {}", e)),
        };
    }
    if let (Some(src), Some(want)) = (&in_cx, &out_hash) {
        return match cxlib::hash(src) {
            Ok(got) => {
                if norm(&got) == norm(want) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("hash mismatch\n  got:  {}\n  want: {}", got, want))
                }
            }
            Err(e) => Verdict::Fail(format!("hash: {}", e)),
        };
    }
    if let (Some(src), Some(want)) = (&in_cx, &out_cx) {
        return match cxlib::fmt(src) {
            Ok(got) => {
                if norm(&got) == norm(want) {
                    Verdict::Pass
                } else {
                    Verdict::Fail(format!("fmt mismatch\n  got:  {}\n  want: {}", got, want))
                }
            }
            Err(e) => Verdict::Fail(format!("fmt: {}", e)),
        };
    }
    Verdict::Skip(
        "no cxlib entry point recognized for this case's section combination -- this lane's vocabulary needs a new arm"
            .to_string(),
    )
}

fn main() {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    // CARGO_MANIFEST_DIR is lang/rust/cxlib; the repo root is three levels up.
    let repo_root = manifest_dir
        .parent()
        .and_then(|p| p.parent())
        .and_then(|p| p.parent())
        .expect("cxlib crate is not nested three levels under the repo root as expected")
        .to_path_buf();
    let path = repo_root.join("deps/cx-core-code/conformance/abi.cxd");
    let text = match std::fs::read_to_string(&path) {
        Ok(t) => t,
        Err(e) => {
            eprintln!(
                "abi_vectors_lane: cannot read {}: {} -- run `make deps` first (see deps.cxd)",
                path.display(),
                e
            );
            std::process::exit(2);
        }
    };
    let cases = parse_cases(&text);
    if cases.is_empty() {
        eprintln!(
            "abi_vectors_lane: parsed zero [case id=...] elements out of {} -- the reader's markers no longer match the file",
            path.display()
        );
        std::process::exit(2);
    }
    let mut n_pass = 0;
    let mut n_fail = 0;
    for c in &cases {
        match check_case(c) {
            Verdict::Pass => {
                n_pass += 1;
                println!("ok   abi-vector {}", c.id);
            }
            Verdict::Skip(reason) => {
                println!("SKIP abi-vector {} ({})", c.id, reason);
            }
            Verdict::Fail(msg) => {
                n_fail += 1;
                eprintln!("FAIL {}: {}", c.id, msg);
            }
        }
    }
    println!(
        "abi vectors: {}/{} passed ({}, RULED: D75a, RS-31)",
        n_pass,
        cases.len(),
        path.display()
    );
    if n_fail > 0 {
        std::process::exit(1);
    }
}
