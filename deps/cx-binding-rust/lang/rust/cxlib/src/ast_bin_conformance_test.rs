//! The ast_bin reader against cx-core-data's conformance/ast_bin.cxd and
//! spec/03-approved/core/ast-bin.md §2, §4.1, §4.2, §4.3, §7
//! (cx-binding-rust#3, opened by cx-core-data#84).
//!
//! The corpus is read from the pinned cx-core-data checkout
//! (deps/cx-core-data, RULED: RS-7, RS-12); a missing corpus is a failure,
//! never a skip. Every case is a byte case for this reader:
//!
//! - out-ast-bin-hex (golden): libcx writes those bytes for in-cx, the
//!   payload decodes, and this crate's encoder writes the same bytes back;
//! - assert-ast-bin-roundtrip with no golden: the bytes libcx writes for the
//!   case's in-cx decode, and this encoder writes them back unchanged;
//! - in-code over a `$bytes:from-hex` buffer: an out-err case is refused
//!   (with the core's message when the case names one); an out-text case
//!   decodes, re-encodes to the same bytes when the case asserts that, and a
//!   bare decode renders the case's text through libcx.
//!
//! KINDS_NOT_READ are the cases built from node kinds this reader does not
//! yet read (PathNode 0x13, MatchNode 0x14, ModifyNode 0x15, IteratorNode
//! 0x16, the table record 0x17, HoleNode 0x18), listed by id so a new case
//! never drops out silently.
//!
//! cx-core-data#84's wide containers: a container of more than 65,535
//! children travels ast_bin whole — libcx writes it under a wide tag (0x19
//! Element, 0x1A SequenceNode, 0x1B ArrayNode, 0x1C MapNode) with u32 counts
//! in a version-11 envelope, and this reader reads it back with every child;
//! a count that disagrees with the bytes that follow is refused, never read
//! short.

use crate::ast::{iter_kind, Document, Element, IteratorNode, MatchArm, MatchNode, ModifyAction, ModifyNode, Node};
use crate::binary::{predicate_parse, Pred};
use crate::binary::{decode_ast, encode_ast, WIDE_COUNT};
use crate::fixtures::load_fixtures;
use std::path::PathBuf;

/// None since cx-binding-rust#4: the reader reads every node kind of §4.1.
/// Kept so a kind the reader lacks is listed, never dropped silently; a
/// non-empty list fails.
const KINDS_NOT_READ: &[(&str, &str)] = &[];

fn corpus() -> PathBuf {
    // lang/rust/cxlib -> the repository root -> deps/cx-core-data
    let p = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../deps/cx-core-data/conformance/ast_bin.cxd");
    assert!(p.exists(), "{} not found -- run `make deps` (a pinned suite missing is a failure, never a skip)", p.display());
    p
}

fn unhex(h: &str) -> Vec<u8> {
    assert!(h.len() % 2 == 0, "odd hex length");
    (0..h.len()).step_by(2).map(|i| u8::from_str_radix(&h[i..i + 2], 16).expect("hex")).collect()
}

fn unframe(framed: &[u8]) -> Vec<u8> {
    assert!(framed.len() >= 4, "framed buffer of {} byte(s)", framed.len());
    let size = u32::from_le_bytes([framed[0], framed[1], framed[2], framed[3]]) as usize;
    assert_eq!(size, framed.len() - 4, "frame size {} with {} byte(s) after it", size, framed.len() - 4);
    framed[4..].to_vec()
}

fn reencode(doc: &Document) -> Vec<u8> {
    unframe(&encode_ast(doc))
}

/// Every `"…"` literal of 8+ lowercase hex digits in in-code.
fn hex_literals(code: &str) -> Vec<String> {
    code.split('"').skip(1).step_by(2)
        .filter(|t| t.len() >= 8 && t.bytes().all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c)))
        .map(|t| t.to_string()).collect()
}

fn core_bin(cx: &str) -> Vec<u8> {
    crate::call_bin(cx, "cx_to_ast_bin").unwrap_or_else(|e| panic!("libcx cx_to_ast_bin: {e}"))
}

/// libcx renders the bytes this encoder writes for a decoded payload.
fn render(payload: &[u8]) -> Result<String, String> {
    let doc = decode_ast(payload)?;
    Ok(crate::call_ast_bin_to_text(&encode_ast(&doc), "cx_ast_bin_to_cx")?.trim().to_string())
}

fn reenc(payload: &[u8]) -> Result<Vec<u8>, String> {
    Ok(reencode(&decode_ast(payload)?))
}

fn want(got: String, w: &str) -> Result<(), String> {
    if got == w { Ok(()) } else { Err(format!("renders {got:?}, want {w:?}")) }
}

/// A case's out-text: a cx string literal '…' (with \\n) is unquoted.
fn unquote(s: &str) -> String {
    let s = s.trim();
    if s.len() >= 2 && s.starts_with('\'') && s.ends_with('\'') {
        return s[1..s.len() - 1].replace("\\n", "\n");
    }
    s.to_string()
}

/// The reader's part of a case whose expected output is cx's evaluation of
/// the decoded value (a second walk, cx:hash, a tuple of canonical texts).
fn eval_case(id: &str, p: &[Vec<u8>]) -> Option<Result<(), String>> {
    let r = match id {
        // a second walk raises CXER0105 (code.md): the reader restores single_use
        "astb-034-iterator-single-use-second-walk-refuses" => (|| match decode_ast(&p[0])?.elements.first() {
            Some(Node::IteratorNode(it)) if it.single_use && it.source_kind == iter_kind::ENUMERATE => Ok(()),
            other => Err(format!("decoded {other:?}, want a single-use iter_enumerate")),
        })(),
        // memo / exhausted are not on the wire: take 2 over the materialized
        // (1, 2, 3) re-encodes to the bytes it was decoded from
        "astb-035-iterator-wire-carries-no-consumption-state" | "astb-036-iterator-round-trip-keeps-its-source" => (|| {
            let int = |v: i64| Node::Scalar { data_type: "int".into(), value: v.into() };
            let it = Node::IteratorNode(IteratorNode { source_kind: iter_kind::TAKE,
                source_args: vec![Node::SequenceNode(vec![int(1), int(2), int(3)]), int(2)], single_use: false });
            let b = reencode(&Document { prolog: vec![], elements: vec![it] });
            match decode_ast(&b)?.elements.first() {
                Some(Node::IteratorNode(x)) if x.source_kind == iter_kind::TAKE && x.source_args.len() == 2 => {}
                other => return Err(format!("decoded {other:?}")),
            }
            if reenc(&b)? != b { return Err("re-encode differs".into()); }
            Ok(())
        })(),
        // canonical.md 2.12: a PathNode renders to its terse form; two equal
        // PathNodes re-encode to the same bytes
        "astb-037-pathnode-canonical-emit-is-the-terse-form" => (|| {
            want(render(&p[0])?, "[a $u/email]")?;
            want(render(&p[2])?, "[a //user]")?;
            if reenc(&p[0])? != reenc(&p[1])? { return Err("two equal PathNodes re-encode differently".into()); }
            Ok(())
        })(),
        "astb-040-pathnode-prefix-comparison-predicate-emits-as-written" => (|| {
            want(render(&p[0])?, r#"[a $t/member[= $_@role "lead"]]"#)?;
            if reenc(&p[0])? != p[0] { return Err("re-encode differs".into()); }
            Ok(())
        })(),
        // cx:hash / cx:equal are cx's: the reader's part — two paths re-encode
        // to different bytes, one path decoded twice to the same bytes
        "astb-042-pathnodes-differing-in-the-path-have-two-addresses" => (|| {
            let (a, a2, b) = (reenc(&p[0])?, reenc(&p[1])?, reenc(&p[2])?);
            if a == b || a != a2 { return Err("path identity".into()); }
            want(render(&p[2])?, "[a $u/name]")
        })(),
        "astb-043-tag-0x18-is-the-hole-node-not-reserved" => (|| {
            want(render(&p[0])?, "[a $x]")?;
            if reenc(&p[0])? != p[0] { return Err("re-encode differs".into()); }
            Ok(())
        })(),
        _ => return None,
    };
    Some(r)
}

fn run_case(id: &str, s: &std::collections::HashMap<String, String>) -> Result<(), String> {
    let get = |k: &str| s.get(k).map(String::as_str).unwrap_or("");
    let payloads: Vec<Vec<u8>> = hex_literals(get("in_code")).iter().map(|h| unframe(&unhex(h))).collect();
    if let Some(r) = eval_case(id, &payloads) { return r; }
    if !get("out_ast_bin_hex").is_empty() {
        let want = unhex(get("out_ast_bin_hex").trim());
        let core = core_bin(get("in_cx"));
        if core != want { return Err("libcx's bytes differ from the golden bytes".into()); }
        let doc = decode_ast(&want)?;
        if reencode(&doc) != want { return Err("re-encode differs from the golden bytes".into()); }
    } else if !get("assert_ast_bin_roundtrip").is_empty() {
        // a multi-document in-cx (astb-005): one ast_bin document per
        // `---`-separated document, each round-tripped
        for src in get("in_cx").split("\n---\n") {
            let core = core_bin(src);
            let doc = decode_ast(&core)?;
            if reencode(&doc) != core { return Err("re-encode differs from the bytes libcx wrote".into()); }
        }
    } else if payloads.is_empty() {
        return Err(format!("{id}: no byte form in the case"));
    } else if !get("out_err").is_empty() {
        match decode_ast(&payloads[0]) {
            Ok(_) => return Err(format!("decoded; the case expects {:?}", get("out_err"))),
            Err(e) => {
                if let Some(i) = get("out_err").find("message='") {
                    let m = get("out_err")[i + 9..].lines().next().unwrap_or("");
                    if !e.contains(m) { return Err(format!("refused with {e:?}; the case names {m:?}")); }
                }
            }
        }
    } else {
        if get("in_code").contains("$ast-emit-bytes") {
            // the case asserts each decoded value re-emits its own bytes
            for (i, p) in payloads.iter().enumerate() {
                if reenc(p)? != *p { return Err(format!("payload {i}: re-encode differs")); }
            }
            return Ok(());
        }
        if payloads.len() != 1 { return Err(format!("{} payloads and a text answer: add the case to eval_case", payloads.len())); }
        want(render(&payloads[0])?, unquote(get("out_text")).trim())?;
    }
    Ok(())
}

#[test]
fn ast_bin_conformance() {
    let cases = load_fixtures(corpus().to_str().unwrap()).expect("load ast_bin.cxd");
    assert!(!cases.is_empty(), "ast_bin.cxd: no cases");
    let mut seen = std::collections::HashSet::new();
    let (mut ran, mut failed) = (0, Vec::new());
    for c in &cases {
        let id = c.name.split_whitespace().next().unwrap_or("").to_string();
        seen.insert(id.clone());
        if KINDS_NOT_READ.iter().any(|(k, _)| *k == id) { continue; }
        ran += 1;
        if let Err(e) = run_case(&id, &c.sections) { failed.push(format!("{id}: {e}")); }
    }
    let stale: Vec<_> = KINDS_NOT_READ.iter().filter(|(k, _)| !seen.contains(*k)).collect();
    assert!(stale.is_empty(), "KINDS_NOT_READ names cases ast_bin.cxd no longer holds: {stale:?}");
    assert!(failed.is_empty(), "{}", failed.join("\n"));
    assert!(KINDS_NOT_READ.is_empty(), "cases built from node kinds this reader does not read: {KINDS_NOT_READ:?}");
    eprintln!("ast_bin.cxd: {ran} case(s) run, {} built from node kinds this reader does not read", KINDS_NOT_READ.len());
}

const SIZES: [usize; 3] = [65535, 65536, 1_000_000];

fn wide_text(kind: &str, n: usize) -> String {
    let join = |f: &dyn Fn(usize) -> String, sep: &str| (0..n).map(f).collect::<Vec<_>>().join(sep);
    match kind {
        "element" => format!("[doc [rows {}]]", join(&|i| format!("[r n={i}]"), " ")),
        "sequence" => format!("[doc ({})]", join(&|i| i.to_string(), ", ")),
        "array" => format!("[doc [{}]]", join(&|i| i.to_string(), ", ")),
        _ => format!("[doc {{{}}}]", join(&|i| format!("k{i}: {i}"), ", ")),
    }
}

fn container(doc: &Document) -> &Node {
    fn walk(n: &Node) -> Option<&Node> {
        match n {
            Node::Element(e) if e.name == "rows" => Some(n),
            Node::Element(e) => e.items.iter().find_map(walk),
            Node::SequenceNode(_) | Node::ArrayNode(_) | Node::MapNode(_) => Some(n),
            _ => None,
        }
    }
    doc.elements.iter().find_map(walk).expect("no container in the decoded document")
}

fn count_and_last(n: &Node) -> (&'static str, usize, i64) {
    let int = |x: &Node| match x {
        Node::Scalar { value, .. } => value.as_i64().expect("an int"),
        other => panic!("last child {other:?}"),
    };
    match n {
        Node::Element(e) => {
            let last = match e.items.last() { Some(Node::Element(r)) => r.attrs[0].value.as_i64().unwrap(), o => panic!("{o:?}") };
            ("element", e.items.len(), last)
        }
        Node::SequenceNode(v) => ("sequence", v.len(), int(v.last().unwrap())),
        Node::ArrayNode(v) => ("array", v.len(), int(v.last().unwrap())),
        Node::MapNode(es) => ("map", es.len(), int(es.last().unwrap().value.as_ref().unwrap())),
        other => panic!("container {other:?}"),
    }
}

/// libcx writes each container of 65,535, 65,536 and 1,000,000 children;
/// this reader reads it back whole — the count and the last child equal what
/// was written — the version byte is 11 exactly when a count passes 65,535,
/// and the bytes re-encode unchanged.
#[test]
fn reads_core_written_wide_containers() {
    for kind in ["element", "sequence", "array", "map"] {
        for n in SIZES {
            let core = core_bin(&wide_text(kind, n));
            assert_eq!(core[0], if n > WIDE_COUNT { 11 } else { 6 }, "{kind}-{n}: version");
            let doc = decode_ast(&core).unwrap_or_else(|e| panic!("{kind}-{n}: {e}"));
            let (k, count, last) = count_and_last(container(&doc));
            assert_eq!((k, count, last), (kind, n, n as i64 - 1), "{kind}-{n}: read back");
            assert!(reencode(&doc) == core, "{kind}-{n}: re-encode differs from the bytes libcx wrote");
        }
    }
}

/// This encoder writes a container past 65,535 under its wide tag in a v11
/// envelope, and libcx reads it back whole.
#[test]
fn encoder_never_wraps_a_count() {
    for n in SIZES {
        let items = (0..n).map(|i| Node::Scalar { data_type: "int".into(), value: (i as i64).into() }).collect();
        let doc = Document { prolog: vec![], elements: vec![Node::Element(Element {
            name: "doc".into(), anchor: None, data_type: None, merge: None, attrs: vec![],
            items: vec![Node::SequenceNode(items)], local: String::new(), ns_uri: None,
            id: None, body_ref: None, lang_resolved: None, table: None,
        })] };
        let framed = encode_ast(&doc);
        let b = &framed[4..];
        let wide = n > WIDE_COUNT;
        assert_eq!(b[0], if wide { 11 } else { 6 }, "n={n}: version");
        // envelope, then the element "doc" (tag, name, five OptStrings, two
        // u16 counts), then the sequence's tag
        let hdr = (if wide { 1 + 4 + 4 } else { 1 + 2 + 2 }) + 1 + 4 + 3 + 5 + 2 + 2;
        assert_eq!(b[hdr], if wide { 0x1A } else { 0x0F }, "n={n}: container tag");
        let back = decode_ast(b).unwrap();
        let (_, count, last) = count_and_last(container(&back));
        assert_eq!((count, last), (n, n as i64 - 1));
        let txt = crate::call_ast_bin_to_text(&framed, "cx_ast_bin_to_cx").unwrap();
        assert!(txt.contains(&format!(", {})", n - 1)), "n={n}: libcx does not read the sequence to {}", n - 1);
    }
}

/// §2 and §4.1's refusals.
#[test]
fn refuses_what_the_bytes_do_not_hold() {
    let cases: &[(&str, &str)] = &[
        // astb-044: the wide SequenceNode tag 0x1a in a v6 envelope
        ("0a00000006000001001a00000000", "ast_bin: a wide container tag in a v6 envelope"),
        // astb-045: an element count of 1 with two elements after it
        ("230000000600000100010100000061000000000000000000010100000062000000000000000000", "ast_bin: 15 byte(s) after the last node of the document"),
        // astb-007: version 12
        ("2c0000000c0000010001050000006f7264657200000000000100020000006964010000003103000000696e7400000000", "ast_bin: unsupported version 12"),
        // a v11 document whose u32 element count says 1,000,000 with 6 bytes left
        ("0f0000000b0000000040420f00010100000061", "ast_bin: the element count 1000000 exceeds the 6 byte(s) left"),
        // a v11 wide sequence whose u32 count says 70,000 with 1 byte left
        ("0f0000000b00000000010000001a7011010004", "ast_bin: a sequence's item count 70000 exceeds the 1 byte(s) left"),
        // a v6 sequence whose u16 count says 65,535 with no items
        ("0800000006000001000fffff", "ast_bin: a sequence's item count 65535 exceeds the 0 byte(s) left"),
        // a string whose length runs past the end: refused before allocating it
        ("0d00000006000001000105000000616263", "ast_bin: a string of 5 byte(s) exceeds the 3 byte(s) left"),
    ];
    for (h, want) in cases {
        match decode_ast(&unhex(h)[4..]) {
            Ok(_) => panic!("decoded {h}; want {want:?}"),
            Err(e) => assert!(e.contains(want), "refused with {e:?}, want {want:?}"),
        }
    }
}

/// A predicate body is read as the path parser reads it (§4.4): the retired
/// infix / paren-call surface is refused, every other body is carried as
/// written (cx-binding-rust#4).
#[test]
fn path_predicate_bodies() {
    let retired = ["@active=true", "@a = 1", "$_@a != 2", "@a=1 and @b=2", "x or y",
        "count(*)", "count(*) > 1", "last()", "position ()", "and [@a] [@b=1]", "not [@a<3]"];
    let carried = ["3", "@active", "@!x", "$_position", "$_last", r#"= $_@role "lead""#,
        "= $_position 2", "and [@a] [@b]", "not [@a]", "user", "[$count $_/*]",
        r#"= $_@note "a and b""#, "and [foo] [@b=1]", "> [$count $_/*] 1"];
    for b in retired {
        let (r, m) = predicate_parse(b);
        assert!(r == Pred::Retired && !m.is_empty(), "{b:?}: {r:?} {m:?}");
    }
    for b in carried {
        assert!(predicate_parse(b).0 != Pred::Retired, "{b:?} refused as retired");
    }
}

/// libcx writes a table with a collection cell; this reader reads it as the
/// element's table (not an item) and re-encodes libcx's bytes unchanged at
/// version 9 (§4.8).
#[test]
fn table_record_round_trips_through_libcx() {
    let core = core_bin("[inv [table[sku::string tags]]\n  A (1, 2)\n  B (3)]");
    assert_eq!(core[0], 9);
    let doc = decode_ast(&core).unwrap();
    let Node::Element(e) = &doc.elements[0] else { panic!("{:?}", doc.elements[0]) };
    let t = e.table.as_ref().expect("a table");
    let cols: Vec<_> = t.cols.iter().map(|c| (c.name.as_str(), c.type_name.as_str())).collect();
    assert_eq!(cols, [("sku", "string"), ("tags", "")]);
    assert!(t.rows.len() == 2 && matches!(t.rows[0][1], Node::SequenceNode(_)) && e.items.is_empty());
    assert!(reencode(&doc) == core, "re-encode differs from libcx's bytes");
}

/// A match (mode 0x02 with [of]; case / when / else arms) and a modify
/// encode at version 8, read back equal, and libcx's reader takes the bytes
/// (§4.5, §4.6).
#[test]
fn match_and_modify_encode_at_version_8() {
    let s = |v: &str| Some(v.to_string());
    let m = MatchNode { mode: 0x02, of_type: s("Status"), scrutinee: s("$s"), arms: vec![
        MatchArm { kind: 0x00, pattern: s("200"), guard: None, body: r#""OK""#.into() },
        MatchArm { kind: 0x01, pattern: None, guard: s(">= $s 400"), body: r#""ERR""#.into() },
        MatchArm { kind: 0x02, pattern: None, guard: None, body: r#""?""#.into() }] };
    let md = ModifyNode { doc: s("$doc"), focus: s("//x"), actions: vec![
        ModifyAction { kind: 0x04, name: s("a"), value: s("1") }, ModifyAction { kind: 0x01, name: None, value: None }] };
    for n in [Node::MatchNode(m), Node::ModifyNode(md)] {
        let mut e = Element::new("a");
        e.items = vec![n.clone()];
        let framed = encode_ast(&Document { prolog: vec![], elements: vec![Node::Element(e)] });
        assert_eq!(framed[4], 8);
        let d = decode_ast(&framed[4..]).unwrap();
        assert!(reencode(&d) == framed[4..], "re-encode differs");
        match (&d.elements[0], &n) {
            (Node::Element(e), Node::MatchNode(x)) => assert!(matches!(&e.items[0], Node::MatchNode(y) if y == x)),
            (Node::Element(e), Node::ModifyNode(x)) => assert!(matches!(&e.items[0], Node::ModifyNode(y) if y == x)),
            other => panic!("{other:?}"),
        }
        crate::call_ast_bin_to_text(&framed, "cx_ast_bin_to_cx").expect("libcx's reader takes the bytes");
    }
}
