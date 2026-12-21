//! Binary wire protocol decoder for cx_to_ast_bin and cx_to_events_bin.
//!
//! Buffer layout: [u32 LE: payload_size][payload bytes]
//!
//! All integers little-endian.
//!   String:  u32(byte_len) + raw UTF-8 bytes
//!   OptStr:  u8(0=absent, 1=present) + str if present
//!   Attr:    str:name + str:value_str + str:inferred_type

use std::io::{Cursor, Read};
use serde_json::Value;

use crate::ast::{Attr, Document, Element, ElementTable, IteratorNode, MapEntry, MatchArm, MatchNode, ModifyAction, ModifyNode, Node, PathNode, PathStep, TableColumn};
use crate::stream::{StreamEvent, StreamEventType};

// ── low-level reader ──────────────────────────────────────────────────────────

struct BufReader<'a> {
    cur: Cursor<&'a [u8]>,
}

impl<'a> BufReader<'a> {
    fn new(data: &'a [u8]) -> Self {
        BufReader { cur: Cursor::new(data) }
    }

    fn u8(&mut self) -> Result<u8, String> {
        let mut buf = [0u8; 1];
        self.cur.read_exact(&mut buf).map_err(|e| format!("binary read u8: {}", e))?;
        Ok(buf[0])
    }

    fn u16(&mut self) -> Result<u16, String> {
        let mut buf = [0u8; 2];
        self.cur.read_exact(&mut buf).map_err(|e| format!("binary read u16: {}", e))?;
        Ok(u16::from_le_bytes(buf))
    }

    fn u32(&mut self) -> Result<u32, String> {
        let mut buf = [0u8; 4];
        self.cur.read_exact(&mut buf).map_err(|e| format!("binary read u32: {}", e))?;
        Ok(u32::from_le_bytes(buf))
    }

    /// The next byte, not consumed.
    fn peek(&self) -> Option<u8> {
        self.cur.get_ref().get(self.cur.position() as usize).copied()
    }

    /// The bytes not yet read.
    fn remaining(&self) -> usize {
        self.cur.get_ref().len().saturating_sub(self.cur.position() as usize)
    }

    /// A count — u32 under a wide tag, u16 otherwise — refused when it is
    /// larger than the bytes left could hold: every node, attribute and map
    /// entry is at least one byte (ast-bin.md §2, cx-core-data#84).
    fn count(&mut self, wide: bool, what: &str) -> Result<usize, String> {
        let n = if wide { self.u32()? as usize } else { self.u16()? as usize };
        let left = self.remaining();
        if n > left {
            return Err(format!("ast_bin: {} {} exceeds the {} byte(s) left", what, n, left));
        }
        Ok(n)
    }

    fn str_(&mut self) -> Result<String, String> {
        let len = self.u32()? as usize;
        // refused before a buffer of that length is allocated
        let left = self.remaining();
        if len > left {
            return Err(format!("ast_bin: a string of {} byte(s) exceeds the {} byte(s) left", len, left));
        }
        let mut buf = vec![0u8; len];
        self.cur.read_exact(&mut buf).map_err(|e| format!("binary read str bytes: {}", e))?;
        String::from_utf8(buf).map_err(|e| format!("binary str utf8: {}", e))
    }

    fn optstr(&mut self) -> Result<Option<String>, String> {
        let flag = self.u8()?;
        if flag == 0 {
            Ok(None)
        } else {
            Ok(Some(self.str_()?))
        }
    }
}

// ── scalar coercion ───────────────────────────────────────────────────────────

fn coerce(type_str: &str, value_str: &str) -> Value {
    match type_str {
        "int"   => value_str.parse::<i64>()
                       .map(Value::from)
                       .unwrap_or_else(|_| Value::String(value_str.to_string())),
        "float" => value_str.parse::<f64>()
                       .ok()
                       .and_then(|f| serde_json::Number::from_f64(f))
                       .map(Value::Number)
                       .unwrap_or_else(|| Value::String(value_str.to_string())),
        "bool"  => Value::Bool(value_str == "true"),
        "null"  => Value::Null,
        _       => Value::String(value_str.to_string()),
    }
}

// ── AST decoder ───────────────────────────────────────────────────────────────

/// The highest ast_bin version this reader decodes (ast-bin.md §2, §7.2): 11 —
/// the wide containers 0x19–0x1C and u32 document counts (cx-core-data#84).
pub const MAX_AST_BIN_VERSION: u8 = 11;

/// The count past which a container takes its wide tag (0x19–0x1C, a u32
/// count) and a document its version-11 envelope (ast-bin.md §2, §4.1).
pub const WIDE_COUNT: usize = 0xFFFF;

/// A wide container tag (0x19–0x1C) is a v11 extension (astb-044).
fn wide_ok(version: u8) -> Result<(), String> {
    if version < 11 {
        return Err(format!("ast_bin: a wide container tag in a v{} envelope — wide containers are a v11 extension", version));
    }
    Ok(())
}

fn read_attr(b: &mut BufReader<'_>, version: u8) -> Result<Attr, String> {
    let name      = b.str_()?;
    let value_str = b.str_()?;
    let type_str  = b.str_()?;
    let value     = coerce(&type_str, &value_str);
    let data_type = if type_str == "string" { None } else { Some(type_str) };
    let is_ref    = if version >= 2 { b.u8()? == 1 } else { false };
    // v5 attr body tail slot: node_flag is RESERVED and MUST be 0 — the
    // node-valued attribute encoding was removed (attributes are
    // scalar-only, D2); a buffer carrying 1 is refused (ast-bin.md §4.2,
    // astb-012).
    if version >= 5 {
        let flag = b.u8()?;
        if flag != 0 {
            return Err(format!("ast_bin: attr body_flag {} — node-valued attribute bodies were removed (scalar-only attributes, ast-bin.md §4.2)", flag));
        }
    }
    let body = None;
    Ok(Attr { name, value, data_type, local: String::new(), ns_uri: None, is_ref, body })
}

fn read_node(b: &mut BufReader<'_>, version: u8) -> Result<Node, String> {
    let tid = b.u8()?;
    match tid {
        0x01 | 0x19 => {
            // 0x19 = Element, wide: u32 attr_count and child_count (v11, cx-core-data#84)
            let wide = tid == 0x19;
            if wide { wide_ok(version)?; }
            let name      = b.str_()?;
            let anchor    = b.optstr()?;
            let data_type = b.optstr()?;
            let merge     = b.optstr()?;
            // v3.4: syntactic ID declaration — version 2+.
            let id        = if version >= 2 { b.optstr()? } else { None };
            // v3.4: body-position reference — version 3+.
            let body_ref  = if version >= 3 { b.optstr()? } else { None };
            let attr_count = b.count(wide, "an element's attribute count")?;
            let mut attrs = Vec::with_capacity(attr_count);
            for _ in 0..attr_count {
                attrs.push(read_attr(b, version)?);
            }
            let mut child_count = b.count(wide, "an element's child count")?;
            // the v9 table record (0x17) rides only in the first child slot,
            // counted in child_count, and is the element's table, not an item
            // (ast-bin.md §4.8)
            let mut table = None;
            if child_count > 0 && b.peek() == Some(0x17) {
                if version < 9 {
                    return Err(format!("ast_bin: table record (0x17) in a v{} envelope — the Element table payload is a v9 extension", version));
                }
                b.u8()?;
                table = Some(read_table_record(b, version)?);
                child_count -= 1;
            }
            let mut items = Vec::with_capacity(child_count);
            for _ in 0..child_count {
                items.push(read_node(b, version)?);
            }
            Ok(Node::Element(Element {
                name, anchor, data_type, merge, attrs, items,
                local: String::new(), ns_uri: None, id, body_ref,
                lang_resolved: None,
                table,
            }))
        }
        0x02 => Ok(Node::Text(b.str_()?)),
        0x03 => {
            let data_type = b.str_()?;
            let value_str = b.str_()?;
            let value     = coerce(&data_type, &value_str);
            Ok(Node::Scalar { data_type, value })
        }
        0x04 => Ok(Node::Comment(b.str_()?)),
        0x05 => Ok(Node::RawText(b.str_()?)),
        0x06 => Ok(Node::EntityRef(b.str_()?)),
        0x07 => Ok(Node::Alias(b.str_()?)),
        0x08 => {
            let target = b.str_()?;
            let data   = b.optstr()?;
            Ok(Node::PI { target, data })
        }
        0x09 => {
            let version    = b.str_()?;
            let encoding   = b.optstr()?;
            let standalone = b.optstr()?;
            Ok(Node::XMLDecl { version, encoding, standalone })
        }
        0x0A => {
            let count = b.count(false, "a directive's attribute count")?;
            let mut attrs = Vec::with_capacity(count);
            for _ in 0..count {
                attrs.push(read_attr(b, version)?);
            }
            // (format version 4) — directive `&anchor` + nested
            // children (cx-core-data:spec/03-approved/core/schema.md §8 standalone fragment form).
            // v1-v3 buffers stop after attrs[].
            let (anchor, items) = if version >= 4 {
                let a = b.optstr()?;
                let child_count = b.count(false, "a directive's child count")?;
                let mut its = Vec::with_capacity(child_count);
                for _ in 0..child_count {
                    its.push(read_node(b, version)?);
                }
                (a, its)
            } else {
                (None, Vec::new())
            };
            Ok(Node::CXDirective { attrs, anchor, items })
        }
        0x0C => {
            let count = b.count(false, "a block's item count")?;
            let mut items = Vec::with_capacity(count);
            for _ in 0..count {
                items.push(read_node(b, version)?);
            }
            Ok(Node::BlockContent(items))
        }
        0x0D => {
            // v3.5 [58] — `[?=EXPR]`.
            let expr = b.str_()?;
            Ok(Node::Interpolation { expr })
        }
        0x0E => {
            // v3.5 [59] — `[?Name attrs body]`.
            let name = b.str_()?;
            let attr_count = b.count(false, "an eval directive's attribute count")?;
            let mut attrs = Vec::with_capacity(attr_count);
            for _ in 0..attr_count {
                attrs.push(read_attr(b, version)?);
            }
            let item_count = b.count(false, "an eval directive's item count")?;
            let mut items = Vec::with_capacity(item_count);
            for _ in 0..item_count {
                items.push(read_node(b, version)?);
            }
            Ok(Node::EvalDirective { name, attrs, items })
        }
        0x0F | 0x10 | 0x1A | 0x1B => {
            // [56a/56b] — SequenceNode (0x0F) `(a, b, c)` /
            // ArrayNode (0x10) `[a, b, c]`: u16:item_count nodes[];
            // 0x1A / 0x1B their wide forms, u32:item_count (v11)
            let wide = tid == 0x1A || tid == 0x1B;
            if wide { wide_ok(version)?; }
            let seq = tid == 0x0F || tid == 0x1A;
            let count = b.count(wide, if seq { "a sequence's item count" } else { "an array's item count" })?;
            let mut items = Vec::with_capacity(count);
            for _ in 0..count {
                items.push(read_node(b, version)?);
            }
            Ok(if seq {
                Node::SequenceNode(items)
            } else {
                Node::ArrayNode(items)
            })
        }
        0x11 | 0x1C => {
            // [56c] — MapNode `{k: v, …}`: u16:entry_count entries[];
            // entry = str:key_type str:key_value node:value (ast_bin §4.3);
            // 0x1C its wide form (v11)
            let wide = tid == 0x1C;
            if wide { wide_ok(version)?; }
            let count = b.count(wide, "a map's entry count")?;
            let mut entries = Vec::with_capacity(count);
            for _ in 0..count {
                let mut key_type = b.str_()?;
                // v10 (ast-bin.md §2, astb-013): a `+decl:<kind>` suffix marks
                // a declaration-only entry `{k: ::T}` — its value is ABSENT;
                // the inert null placeholder that follows is read and never
                // surfaced.
                let decl = key_type.find("+decl:").map(|i| {
                    let k = key_type[i + 6..].to_string();
                    key_type.truncate(i);
                    k
                });
                let key_str = b.str_()?;
                let key_value = coerce(&key_type, &key_str);
                let v = read_node(b, version)?;
                let value = if decl.is_some() { None } else { Some(v) };
                entries.push(MapEntry { key_type, key_value, value, decl });
            }
            Ok(Node::MapNode(entries))
        }
        0x13 => read_path_node(b),             // PathNode (§4.4)
        0x14 => read_match_node(b),            // MatchNode (§4.5)
        0x15 => read_modify_node(b),           // ModifyNode (§4.6)
        0x16 => read_iterator_node(b, version), // IteratorNode (§4.7)
        // the table record is not a node: anywhere but an element's first
        // child slot it is refused (§4.8, astb-015, astb-016)
        0x17 => Err(format!("ast_bin: table record (0x17) outside the first child slot of an Element at offset {}", b.cur.position() - 1)),
        0x18 => Ok(Node::HoleNode(b.str_()?)), // HoleNode `$name` (§4.1)
        0xFF => {
            // skip node — no payload, return empty text
            Ok(Node::Text(String::new()))
        }
        // Any other tag has an unknown payload; skipping it would
        // desynchronize the reader — refused (§4.1, astb-010, astb-011).
        other => Err(format!("ast_bin: unknown node tag 0x{:02x}", other)),
    }
}

/// Decode a binary AST payload into a `Document`.
pub fn decode_ast(data: &[u8]) -> Result<Document, String> {
    let mut b = BufReader::new(data);
    let version = b.u8()?;
    // 1..11 decode (§7.1); a higher version byte is refused (§7.2, astb-007)
    if version < 1 || version > MAX_AST_BIN_VERSION {
        return Err(format!("ast_bin: unsupported version {}", version));
    }
    // v11 (cx-core-data#84): the two document counts are u32
    let wide = version >= 11;
    let prolog_count = b.count(wide, "the prolog count")?;
    let mut prolog   = Vec::with_capacity(prolog_count);
    for _ in 0..prolog_count {
        prolog.push(read_node(&mut b, version)?);
    }
    let elem_count = b.count(wide, "the element count")?;
    let mut elements = Vec::with_capacity(elem_count);
    for _ in 0..elem_count {
        elements.push(read_node(&mut b, version)?);
    }
    // bytes after the last node: a count disagrees with the bytes that
    // follow — refused, never read short (ast-bin.md §2, astb-045)
    if b.remaining() != 0 {
        return Err(format!("ast_bin: {} byte(s) after the last node of the document — a count disagrees with the bytes that follow (ast-bin.md §2)", b.remaining()));
    }
    Ok(Document { prolog, elements })
}

// ── ast_bin §4.4–§4.8 node kinds (cx-binding-rust#4) ────────────────────────

const PATH_FORM_NAMES: [&str; 4] = ["descendant", "absolute", "relative", "binding"];
const ARM_NAMES: [&str; 3] = ["case_arm", "when_arm", "else_arm"];
const ACTION_NAMES: [&str; 11] = ["set", "delete", "using", "rename", "set-attr", "delete-attr",
    "append", "prepend", "insert-before", "insert-after", "replace"];

fn action_has_name(k: u8) -> bool { k == 0x03 || k == 0x04 || k == 0x05 }
fn action_has_value(k: u8) -> bool { k != 0x01 && k != 0x03 && k != 0x05 }

fn read_strings(b: &mut BufReader<'_>, n: usize) -> Result<Vec<String>, String> {
    (0..n).map(|_| b.str_()).collect()
}

/// Reads n predicate bodies and refuses one in the retired infix /
/// paren-call surface (§4.4, astb-041).
fn read_path_preds(b: &mut BufReader<'_>, n: usize) -> Result<Vec<String>, String> {
    let preds = read_strings(b, n)?;
    for p in &preds {
        if let (Pred::Retired, msg) = predicate_parse(p) {
            return Err(format!("ast_bin: PathNode predicate {}: {}", p, msg));
        }
    }
    Ok(preds)
}

fn read_path_node(b: &mut BufReader<'_>) -> Result<Node, String> {
    let form = b.u8()?;
    if form > 0x03 {
        return Err(format!("ast_bin: invalid PathNode form byte 0x{:02x} (expected 0x00..0x03)", form));
    }
    let binding = b.optstr()?;
    // form / binding consistency (astb-020, astb-021)
    if form == 0x03 && binding.is_none() {
        return Err("ast_bin: PathNode form=binding requires binding present".into());
    }
    if form != 0x03 && binding.is_some() {
        return Err(format!("ast_bin: PathNode form={} forbids binding (saw present=1)", PATH_FORM_NAMES[form as usize]));
    }
    let n = b.count(false, "a PathNode's step count")?;
    let mut steps = Vec::with_capacity(n);
    for _ in 0..n {
        let axis = b.u8()?;
        if axis > 0x0B {
            return Err(format!("ast_bin: invalid PathStep axis byte 0x{:02x} (expected 0x00..0x0B)", axis));
        }
        let kind = b.u8()?;
        if kind > 0x07 {
            return Err(format!("ast_bin: invalid PathStep node_test_kind byte 0x{:02x} (expected 0x00..0x07)", kind));
        }
        let mut name = b.str_()?;
        if kind == 0x01 || kind >= 0x04 {
            name.clear(); // a kind test carries no name (§4.4)
        }
        let sb = b.optstr()?;
        let pc = b.count(false, "a PathStep's predicate count")?;
        let predicates = read_path_preds(b, pc)?;
        steps.push(PathStep { axis, node_test_kind: kind, node_test_name: name, binding: sb, predicates });
    }
    let pc = b.count(false, "a PathNode's predicate count")?;
    let predicates = read_path_preds(b, pc)?;
    Ok(Node::PathNode(PathNode { form, binding, steps, predicates }))
}

fn read_match_node(b: &mut BufReader<'_>) -> Result<Node, String> {
    let mode = b.u8()?;
    if mode > 0x02 {
        return Err(format!("ast_bin: invalid MatchNode mode byte 0x{:02x} (expected 0x00 scrutinee, 0x01 predicate-only, or 0x02 scrutinee+[of])", mode));
    }
    let mut of_type = None;
    if mode == 0x02 {
        // the [of] slot is written only under mode 0x02 (§4.5)
        of_type = b.optstr()?;
        if of_type.is_none() {
            return Err("ast_bin: MatchNode mode=scrutinee+[of] requires the [of] type present".into());
        }
    }
    let scrutinee = b.optstr()?;
    if mode != 0x01 && scrutinee.is_none() {
        return Err("ast_bin: MatchNode mode=scrutinee requires scrutinee present".into());
    }
    if mode == 0x01 && scrutinee.is_some() {
        return Err("ast_bin: MatchNode mode=predicate-only forbids scrutinee (saw present=1)".into());
    }
    let n = b.count(false, "a MatchNode's arm count")?;
    let mut arms = Vec::with_capacity(n);
    for i in 0..n {
        let kind = b.u8()?;
        if kind > 0x02 {
            return Err(format!("ast_bin: invalid MatchArm arm_kind byte 0x{:02x} (expected 0x00..0x02)", kind));
        }
        let pattern = b.optstr()?;
        let guard = b.optstr()?;
        if kind == 0x00 && pattern.is_none() {
            return Err("ast_bin: MatchArm arm_kind=case_arm requires pattern present".into());
        }
        if kind != 0x00 && pattern.is_some() {
            return Err(format!("ast_bin: MatchArm arm_kind={} forbids pattern (saw present=1)", ARM_NAMES[kind as usize]));
        }
        if kind == 0x01 && guard.is_none() {
            return Err("ast_bin: MatchArm arm_kind=when_arm requires guard present (the :when predicate body)".into());
        }
        if kind == 0x02 && guard.is_some() {
            return Err("ast_bin: MatchArm arm_kind=else_arm forbids guard (saw present=1)".into());
        }
        let body = b.str_()?;
        if kind == 0x02 && i != n - 1 {
            return Err(format!("ast_bin: MatchNode :else arm must be last (saw else_arm at index {} of {})", i, n));
        }
        if mode == 0x01 && kind == 0x00 {
            return Err(format!("ast_bin: MatchNode mode=predicate-only forbids :case arms (saw case_arm at index {})", i));
        }
        arms.push(MatchArm { kind, pattern, guard, body });
    }
    Ok(Node::MatchNode(MatchNode { mode, of_type, scrutinee, arms }))
}

fn read_modify_node(b: &mut BufReader<'_>) -> Result<Node, String> {
    let doc = b.optstr()?;
    let focus = b.optstr()?;
    let n = b.count(false, "a ModifyNode's action count")?;
    let mut actions = Vec::with_capacity(n);
    for i in 0..n {
        let kind = b.u8()?;
        if kind > 0x0A {
            return Err(format!("ast_bin: invalid ModifyAction action_kind byte 0x{:02x} at index {} (expected 0x00..0x0A)", kind, i));
        }
        let name = b.optstr()?;
        let value = b.optstr()?;
        let kn = ACTION_NAMES[kind as usize];
        if action_has_name(kind) && name.is_none() {
            return Err(format!("ast_bin: ModifyAction action_kind={} requires name present (at action index {})", kn, i));
        }
        if !action_has_name(kind) && name.is_some() {
            return Err(format!("ast_bin: ModifyAction action_kind={} forbids name (saw present=1 at action index {})", kn, i));
        }
        if action_has_value(kind) && value.is_none() {
            return Err(format!("ast_bin: ModifyAction action_kind={} requires value present (at action index {})", kn, i));
        }
        if !action_has_value(kind) && value.is_some() {
            return Err(format!("ast_bin: ModifyAction action_kind={} forbids value (saw present=1 at action index {})", kn, i));
        }
        actions.push(ModifyAction { kind, name, value });
    }
    Ok(Node::ModifyNode(ModifyNode { doc, focus, actions }))
}

/// §4.7's per-kind source_args shape as (min, max); max None = at least min.
fn iter_arg_bounds(kind: u8) -> (usize, Option<usize>) {
    match kind {
        0x00 | 0x0A => (3, Some(3)),
        0x01 | 0x02 | 0x03 | 0x04 | 0x08 | 0x0C | 0x0D => (2, Some(2)),
        0x05 | 0x06 => (1, None),
        _ => (1, Some(1)), // 0x07 enumerate, 0x09 cycle, 0x0B flatten
    }
}

const ITER_NAMES: [&str; 14] = ["iter_range", "iter_map", "iter_filter", "iter_take", "iter_drop",
    "iter_concat", "iter_zip", "iter_enumerate", "iter_chunks", "iter_cycle", "iter_scan",
    "iter_flatten", "iter_partition", "iter_group_by"];

fn read_iterator_node(b: &mut BufReader<'_>, version: u8) -> Result<Node, String> {
    // source_kind is §4.7's wire table 0x00..0x0D; 0x0E..0xFF are reserved
    // and refused (astb-032)
    let kind = b.u8()?;
    if kind > 0x0D {
        return Err(format!("ast_bin: reserved IteratorNode source_kind 0x{:02x} (§4.7 defines 0x00..0x0D)", kind));
    }
    let single = b.u8()?;
    if single > 1 {
        return Err(format!("ast_bin: reserved IteratorNode single_use byte 0x{:02x}", single));
    }
    let n = b.count(false, "an iterator's argument count")?;
    // the per-kind argument shape is fixed (§4.7): a count outside it is
    // refused (astb-044, cx-core-data#8)
    let (lo, hi) = iter_arg_bounds(kind);
    if n < lo || hi.map_or(false, |h| n > h) {
        let shape = match hi {
            None => format!("at least {}", lo),
            Some(h) if h == lo => format!("exactly {}", lo),
            Some(h) => format!("{}..{}", lo, h),
        };
        return Err(format!("ast_bin: IteratorNode {} takes {} source argument(s), got {} (§4.7)", ITER_NAMES[kind as usize], shape, n));
    }
    let mut source_args = Vec::with_capacity(n);
    for _ in 0..n {
        source_args.push(read_node(b, version)?);
    }
    Ok(Node::IteratorNode(IteratorNode { source_kind: kind, source_args, single_use: single == 1 }))
}

/// The table record body after its 0x17 tag (§4.8).
fn read_table_record(b: &mut BufReader<'_>, version: u8) -> Result<ElementTable, String> {
    let col_count = b.count(false, "a table record's column count")?;
    let mut cols = Vec::with_capacity(col_count);
    for _ in 0..col_count {
        let name = b.str_()?;
        let type_name = b.str_()?;
        cols.push(TableColumn { name, type_name });
    }
    let row_count = b.count(true, "a table record's row count")?;
    let mut rows = Vec::with_capacity(row_count);
    for r in 0..row_count {
        let cell_count = b.u16()? as usize;
        if cell_count != col_count {
            return Err(format!("ast_bin: table row {} carries {} cells; header declares {} columns", r, cell_count, col_count));
        }
        let mut row = Vec::with_capacity(cell_count);
        for c in 0..cell_count {
            let n = read_node(b, version)?;
            // a cell is a scalar of the five base kinds or a collection,
            // refused loudly otherwise (astb-017, astb-018)
            match &n {
                Node::Scalar { data_type, .. } => {
                    if !matches!(data_type.as_str(), "int" | "float" | "bool" | "null" | "string") {
                        return Err(format!("ast_bin: table row {} cell {}: a Scalar cell of data_type {} (cells are int, float, bool, null or string; §4.8)", r, c, data_type));
                    }
                }
                Node::SequenceNode(_) | Node::ArrayNode(_) | Node::MapNode(_) => {}
                other => return Err(format!("ast_bin: table row {} cell {}: {:?} is not a table cell (§4.8)", r, c, std::mem::discriminant(other))),
            }
            row.push(n);
        }
        rows.push(row);
    }
    Ok(ElementTable { cols, rows })
}

fn enc_strs(out: &mut Vec<u8>, v: &[String], site: &str) {
    cnt16(out, v.len(), site);
    for s in v { enc_str(out, s); }
}

fn enc_path_node(out: &mut Vec<u8>, p: &PathNode) {
    out.push(0x13);
    out.push(p.form);
    enc_optstr(out, p.binding.as_deref());
    cnt16(out, p.steps.len(), "a PathNode's step count");
    for s in &p.steps {
        out.push(s.axis);
        out.push(s.node_test_kind);
        enc_str(out, &s.node_test_name);
        enc_optstr(out, s.binding.as_deref());
        enc_strs(out, &s.predicates, "a PathStep's predicate count");
    }
    enc_strs(out, &p.predicates, "a PathNode's predicate count");
}

fn enc_match_node(out: &mut Vec<u8>, m: &MatchNode) {
    out.push(0x14);
    out.push(m.mode);
    if m.mode == 0x02 { enc_optstr(out, m.of_type.as_deref()); }
    enc_optstr(out, m.scrutinee.as_deref());
    cnt16(out, m.arms.len(), "a MatchNode's arm count");
    for a in &m.arms {
        out.push(a.kind);
        enc_optstr(out, a.pattern.as_deref());
        enc_optstr(out, a.guard.as_deref());
        enc_str(out, &a.body);
    }
}

fn enc_modify_node(out: &mut Vec<u8>, m: &ModifyNode) {
    out.push(0x15);
    enc_optstr(out, m.doc.as_deref());
    enc_optstr(out, m.focus.as_deref());
    cnt16(out, m.actions.len(), "a ModifyNode's action count");
    for a in &m.actions {
        out.push(a.kind);
        enc_optstr(out, a.name.as_deref());
        enc_optstr(out, a.value.as_deref());
    }
}

fn enc_table_record(out: &mut Vec<u8>, t: &ElementTable) {
    out.push(0x17);
    cnt16(out, t.cols.len(), "a table record's column count");
    for c in &t.cols {
        enc_str(out, &c.name);
        enc_str(out, &c.type_name);
    }
    enc_u32(out, t.rows.len() as u32);
    for row in &t.rows {
        cnt16(out, row.len(), "a table record row's cell count");
        for cell in row { enc_node(out, cell); }
    }
}

// ── predicate bodies (§4.4) ──────────────────────────────────────────────────
// A predicate body is read as the path parser reads it (cx-core-data
// vcx/cx/predicate_expr.v predicate_expr_parse): an atomic template, a body
// carried as written, or the RETIRED infix / paren-call surface (grammar
// [132]–[134]) it refuses (astb-041).

#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) enum Pred { Ok, Err, Retired }

fn name_start(b: u8) -> bool { b.is_ascii_lowercase() || b.is_ascii_uppercase() || b == b'_' }
fn name_cont(b: u8) -> bool { name_start(b) || b.is_ascii_digit() || b == b'-' }

struct PredCursor<'a> { s: &'a [u8], p: usize }

impl<'a> PredCursor<'a> {
    fn at_end(&self) -> bool { self.p >= self.s.len() }
    fn peek(&self) -> u8 { self.peek_at(0) }
    fn peek_at(&self, off: usize) -> u8 { *self.s.get(self.p + off).unwrap_or(&0) }
    fn adv(&mut self) { if self.p < self.s.len() { self.p += 1; } }
    fn ws(&mut self) { while !self.at_end() && matches!(self.peek(), b' ' | b'\t' | b'\n' | b'\r') { self.adv(); } }
    fn name(&mut self) -> &'a str {
        let st = self.p;
        if self.at_end() || !name_start(self.peek()) { return ""; }
        self.adv();
        while !self.at_end() && name_cont(self.peek()) { self.adv(); }
        std::str::from_utf8(&self.s[st..self.p]).unwrap_or("")
    }
    fn int_(&mut self) -> Option<u64> {
        let st = self.p;
        while !self.at_end() && self.peek().is_ascii_digit() { self.adv(); }
        if self.p == st { return None; }
        Some(std::str::from_utf8(&self.s[st..self.p]).ok()?.parse::<u64>().unwrap_or(u64::MAX))
    }
    fn op(&mut self) -> Option<String> {
        if self.at_end() { return None; }
        match self.peek() {
            b'=' => { self.adv(); Some("=".into()) }
            b'!' => if self.peek_at(1) == b'=' { self.adv(); self.adv(); Some("!=".into()) } else { None },
            c @ (b'<' | b'>') => {
                self.adv();
                if !self.at_end() && self.peek() == b'=' { self.adv(); Some(format!("{}=", c as char)) } else { Some((c as char).to_string()) }
            }
            _ => None,
        }
    }
    fn rhs(&mut self) -> bool {
        self.ws();
        if self.at_end() { return false; }
        let b = self.peek();
        if b == b'"' || b == b'\'' {
            self.adv();
            while !self.at_end() && self.peek() != b {
                if self.peek() == b'\\' { self.adv(); if !self.at_end() { self.adv(); } continue; }
                self.adv();
            }
            if self.at_end() { return false; }
            self.adv();
            return true;
        }
        if b.is_ascii_digit() || b == b'-' || b == b'+' {
            if b == b'-' || b == b'+' { self.adv(); }
            let mut digit = false;
            while !self.at_end() && self.peek().is_ascii_digit() { self.adv(); digit = true; }
            if !self.at_end() && self.peek() == b'.' {
                self.adv();
                while !self.at_end() && self.peek().is_ascii_digit() { self.adv(); digit = true; }
            }
            return digit;
        }
        if name_start(b) { return !self.name().is_empty(); }
        false
    }
    fn bracket_body(&mut self) -> Option<&'a str> {
        if self.peek() != b'[' { return None; }
        let st = self.p + 1;
        let mut depth = 0i32;
        while !self.at_end() {
            let b = self.peek();
            if b == b'"' || b == b'\'' {
                self.adv();
                while !self.at_end() && self.peek() != b {
                    if self.peek() == b'\\' { self.adv(); }
                    self.adv();
                }
                self.adv();
                continue;
            }
            if b == b'[' { depth += 1; } else if b == b']' {
                depth -= 1;
                if depth == 0 {
                    let body = std::str::from_utf8(&self.s[st..self.p]).ok();
                    self.adv();
                    return body;
                }
            }
            self.adv();
        }
        None
    }
}

fn leads_word(src: &str, word: &str) -> bool {
    let t = src.trim_matches(|c| c == ' ' || c == '\t' || c == '\n' || c == '\r');
    t.starts_with(word) && t.len() > word.len() && matches!(t.as_bytes()[word.len()], b' ' | b'\t' | b'\n' | b'[')
}

fn leads_with_word_operator(src: &str) -> bool {
    let t = src.trim_matches(|c| c == ' ' || c == '\t' || c == '\n' || c == '\r');
    for w in ["and", "or", "not", "cast", "union", "intersect", "except"] {
        if t == w { return false; }
        if leads_word(t, w) { return true; }
    }
    false
}

fn has_bool_keyword(src: &str) -> bool {
    let s = src.as_bytes();
    let mut i = 0;
    while i < s.len() {
        let b = s[i];
        if b == b'"' || b == b'\'' {
            i += 1;
            while i < s.len() && s[i] != b {
                if s[i] == b'\\' && i + 1 < s.len() { i += 2; continue; }
                i += 1;
            }
            i += 1;
            continue;
        }
        if name_start(b) && (i == 0 || !name_cont(s[i - 1])) {
            let mut end = i + 1;
            while end < s.len() && name_cont(s[end]) { end += 1; }
            if &s[i..end] == b"and" || &s[i..end] == b"or" { return true; }
            i = end;
            continue;
        }
        i += 1;
    }
    false
}

/// The path parser's answer for a predicate body, and the refusal message
/// for the retired surface.
pub(crate) fn predicate_parse(src: &str) -> (Pred, String) {
    if src.is_empty() { return (Pred::Err, String::new()); }
    let mut c = PredCursor { s: src.as_bytes(), p: 0 };
    c.ws();
    if !leads_with_word_operator(src) && has_bool_keyword(src) {
        return (Pred::Retired, "infix `and`/`or` in a CXPath predicate is retired — write the prefix form `[and P Q]` (code.md §5.5.2)".into());
    }
    if !c.at_end() && matches!(c.peek(), b'=' | b'!' | b'<' | b'>') { return pred_prefix_compare(&mut c); }
    if leads_word(src, "and") || leads_word(src, "or") || leads_word(src, "not") { return pred_connective(&mut c); }
    if !c.at_end() && c.peek() == b'$' && c.peek_at(1) == b'_' {
        c.adv(); c.adv();
        if !c.at_end() && c.peek() == b'@' { return pred_attr(&mut c); }
        let suffix = c.name();
        c.ws();
        if !c.at_end() || !matches!(suffix, "position" | "last" | "") { return (Pred::Err, String::new()); }
        return (Pred::Ok, String::new());
    }
    if !c.at_end() && c.peek() == b'@' { return pred_attr(&mut c); }
    if !c.at_end() && c.peek().is_ascii_digit() {
        let n = c.int_().unwrap_or(0);
        c.ws();
        return if c.at_end() && n >= 1 { (Pred::Ok, String::new()) } else { (Pred::Err, String::new()) };
    }
    if !c.at_end() && name_start(c.peek()) {
        let name = c.name();
        c.ws();
        if !c.at_end() && c.peek() == b'(' {
            let hint = if name == "last" { "write `[= $_position $_last]`" } else { "use the head-dispatch builtin with the context binding, e.g. `[> [$count $_/*] 1]`" };
            return (Pred::Retired, format!("paren-call `{}(…)` in a CXPath predicate is retired — {} (code.md §6.3)", name, hint));
        }
    }
    (Pred::Err, String::new())
}

fn pred_attr(c: &mut PredCursor<'_>) -> (Pred, String) {
    c.adv(); // @
    let name = c.name();
    if name.is_empty() { return (Pred::Err, String::new()); }
    c.ws();
    if c.at_end() { return (Pred::Ok, String::new()); }
    if let Some(op) = c.op() {
        return (Pred::Retired, format!("infix attribute comparison `[@{}{}…]` is retired — write the prefix operator form `[{} $_@{} …]` (code.md §5.5.2)", name, op, op, name));
    }
    (Pred::Err, String::new())
}

fn pred_prefix_compare(c: &mut PredCursor<'_>) -> (Pred, String) {
    let err = (Pred::Err, String::new());
    let op = match c.op() { Some(o) => o, None => return err };
    c.ws();
    if c.at_end() || c.peek() != b'$' || c.peek_at(1) != b'_' { return err; }
    c.adv(); c.adv();
    if !c.at_end() && c.peek() == b'@' {
        c.adv();
        if c.name().is_empty() { return err; }
        c.ws();
        if !c.rhs() { return err; }
        c.ws();
        return if c.at_end() { (Pred::Ok, String::new()) } else { err };
    }
    if c.name() == "position" && op == "=" {
        c.ws();
        let n = match c.int_() { Some(n) => n, None => return err };
        c.ws();
        return if c.at_end() && n >= 1 { (Pred::Ok, String::new()) } else { err };
    }
    err
}

fn pred_connective(c: &mut PredCursor<'_>) -> (Pred, String) {
    let word = c.name();
    let mut children = 0;
    loop {
        c.ws();
        if c.at_end() { break; }
        if c.peek() != b'[' { return (Pred::Err, String::new()); }
        let sub = match c.bracket_body() { Some(s) => s, None => return (Pred::Err, String::new()) };
        // a child that is not an atomic template ends the parse there, as
        // the path parser's does; a retired child refuses the whole body
        let (res, msg) = predicate_parse(sub);
        if res != Pred::Ok { return (res, msg); }
        children += 1;
    }
    if (word == "not" && children != 1) || (word != "not" && children < 2) { return (Pred::Err, String::new()); }
    (Pred::Ok, String::new())
}

// ── Events decoder ────────────────────────────────────────────────────────────

fn read_stream_attr(b: &mut BufReader<'_>) -> Result<Attr, String> {
    let name      = b.str_()?;
    let value_str = b.str_()?;
    let type_str  = b.str_()?;
    let value     = coerce(&type_str, &value_str);
    let data_type = if type_str == "string" { None } else { Some(type_str) };
    // v3.4: is_ref flag — events buffer follows ast_bin v2.
    let is_ref    = b.u8()? == 1;
    // v3.5: BracketBody attr body tail (events buffer
    // follows ast_bin v5 attr layout). Body items are read but
    // discarded — events are a flattened view of the AST.
    let body_flag = b.u8()?;
    if body_flag == 1 {
        let count = b.u16()? as usize;
        for _ in 0..count {
            let _ = read_node(b, 5)?;
        }
    } else if body_flag != 0 {
        return Err(format!("ast_bin: invalid attr body_flag {}", body_flag));
    }
    Ok(Attr { name, value, data_type, local: String::new(), ns_uri: None, is_ref, body: None })
}

fn read_one_event_type(b: &mut BufReader<'_>) -> Result<StreamEventType, String> {
    let tid = b.u8()?;
    Ok(match tid {
            0x01 => StreamEventType::StartDoc,
            0x02 => StreamEventType::EndDoc,
            0x03 => {
                let name      = b.str_()?;
                let anchor    = b.optstr()?;
                let data_type = b.optstr()?;
                let _merge    = b.optstr()?;
                let attr_count = b.u16()? as usize;
                let mut attrs = Vec::with_capacity(attr_count);
                for _ in 0..attr_count {
                    attrs.push(read_stream_attr(b)?);
                }
                StreamEventType::StartElement { name, anchor, data_type, merge: _merge, attrs }
            }
            0x04 => StreamEventType::EndElement { name: b.str_()? },
            0x05 => StreamEventType::Text(b.str_()?),
            0x06 => {
                let data_type = b.str_()?;
                let value_str = b.str_()?;
                let value     = coerce(&data_type, &value_str);
                StreamEventType::Scalar { data_type, value }
            }
            0x07 => StreamEventType::Comment(b.str_()?),
            0x08 => {
                let target = b.str_()?;
                let data   = b.optstr()?;
                StreamEventType::PI { target, data }
            }
            0x09 => StreamEventType::EntityRef(b.str_()?),
            0x0A => StreamEventType::RawText(b.str_()?),
            0x0B => StreamEventType::Alias(b.str_()?),
        other => return Err(format!("unknown event type: 0x{:02X}", other)),
    })
}

/// Decode a binary events payload (whole-buffer form, [u32 count][events...])
/// into a `Vec<StreamEvent>`.
pub fn decode_events(data: &[u8]) -> Result<Vec<StreamEvent>, String> {
    let mut b = BufReader::new(data);
    let count = b.u32()? as usize;
    let mut events = Vec::with_capacity(count);
    for _ in 0..count {
        let event_type = read_one_event_type(&mut b)?;
        events.push(StreamEvent { event_type });
    }
    Ok(events)
}

/// Decode a single event from a payload (no [u32 count] prefix). Used
/// by the handle-based EventStream for per-event decoding.
pub fn decode_one_event(data: &[u8]) -> Result<StreamEvent, String> {
    let mut b = BufReader::new(data);
    Ok(StreamEvent { event_type: read_one_event_type(&mut b)? })
}

// ── Binary AST encoder (Phase 5 / CB-1) ──────────────────────────────────────
// Inverse of decode_ast. Produces a FRAMED [u32 LE size][payload] buffer that
// matches V's emit_ast_bin output. Used by Document::to_ast_bin to feed
// cx_ast_bin_to_<format> directly without the to_cx round-trip.

fn enc_u16(out: &mut Vec<u8>, v: u16) { out.extend_from_slice(&v.to_le_bytes()); }
fn enc_u32(out: &mut Vec<u8>, v: u32) { out.extend_from_slice(&v.to_le_bytes()); }
fn enc_str(out: &mut Vec<u8>, s: &str) {
    enc_u32(out, s.len() as u32);
    out.extend_from_slice(s.as_bytes());
}
fn enc_optstr(out: &mut Vec<u8>, s: Option<&str>) {
    match s {
        None => out.push(0),
        Some(v) => { out.push(1); enc_str(out, v); }
    }
}

/// Serialize a Scalar/Attr value to its canonical CX string form
/// (matching V's scalar_value_str). For serde_json::Value:
///   Null         -> "null"
///   Bool(true)   -> "true"
///   Bool(false)  -> "false"
///   Number       -> Number::to_string
///   String       -> the inner string verbatim
///   Array/Object -> serde_json default repr (rare for scalar slots)
fn scalar_value_str(v: &Value) -> String {
    match v {
        Value::Null     => "null".to_string(),
        Value::Bool(b)  => if *b { "true".to_string() } else { "false".to_string() },
        Value::Number(n)=> n.to_string(),
        Value::String(s)=> s.clone(),
        other           => other.to_string(),
    }
}

fn enc_attr(out: &mut Vec<u8>, a: &Attr) {
    enc_str(out, &a.name);
    let dt = a.data_type.as_deref().unwrap_or("string");
    enc_str(out, &scalar_value_str(&a.value));
    enc_str(out, dt);
    // v3.4: is_ref flag — format version 2.
    out.push(if a.is_ref { 1 } else { 0 });
    // v3.5: BracketBody attribute body tail — format version 5.
    match &a.body {
        None => out.push(0),
        Some(body) => {
            out.push(1);
            enc_u16(out, body.len() as u16);
            for n in body { enc_node(out, n); }
        }
    }
}

/// A 16-bit count at a site with no wide form (ast-bin.md §2, §4.1): past
/// 65,535 it is refused by name, never written wrapped (§7.3: there is no
/// silent-loss path).
fn cnt16(out: &mut Vec<u8>, n: usize, site: &str) {
    if n > WIDE_COUNT {
        panic!("ast_bin: {} of {} exceeds the 65,535 a 16-bit count holds (ast-bin.md §4.1)", site, n);
    }
    enc_u16(out, n as u16);
}

/// A container count: u32 under a wide tag, u16 otherwise.
fn cnt(out: &mut Vec<u8>, n: usize, wide: bool) {
    if wide { enc_u32(out, n as u32) } else { enc_u16(out, n as u16) }
}

fn enc_node(out: &mut Vec<u8>, n: &Node) {
    match n {
        Node::Element(e) => {
            // more than 65,535 attributes or children: the wide tag 0x19 with
            // u32 counts (v11, cx-core-data#84)
            // the table record rides as the first child (§4.8)
            let children = e.items.len() + usize::from(e.table.is_some());
            let wide = e.attrs.len() > WIDE_COUNT || children > WIDE_COUNT;
            out.push(if wide { 0x19 } else { 0x01 });
            enc_str(out, &e.name);
            enc_optstr(out, e.anchor.as_deref());
            enc_optstr(out, e.data_type.as_deref());
            enc_optstr(out, e.merge.as_deref());
            // v3.4: syntactic ID declaration — format version 2.
            enc_optstr(out, e.id.as_deref());
            // v3.4: body-position reference — format version 3.
            enc_optstr(out, e.body_ref.as_deref());
            cnt(out, e.attrs.len(), wide);
            for a in &e.attrs { enc_attr(out, a); }
            cnt(out, children, wide);
            if let Some(t) = &e.table { enc_table_record(out, t); }
            for c in &e.items { enc_node(out, c); }
        }
        Node::Text(s)            => { out.push(0x02); enc_str(out, s); }
        Node::Scalar { data_type, value } => {
            out.push(0x03);
            enc_str(out, data_type);
            enc_str(out, &scalar_value_str(value));
        }
        Node::Comment(s)         => { out.push(0x04); enc_str(out, s); }
        Node::RawText(s)         => { out.push(0x05); enc_str(out, s); }
        Node::EntityRef(s)       => { out.push(0x06); enc_str(out, s); }
        Node::Alias(s)           => { out.push(0x07); enc_str(out, s); }
        Node::PI { target, data } => {
            out.push(0x08);
            enc_str(out, target);
            enc_optstr(out, data.as_deref());
        }
        Node::XMLDecl { version, encoding, standalone } => {
            out.push(0x09);
            enc_str(out, version);
            enc_optstr(out, encoding.as_deref());
            enc_optstr(out, standalone.as_deref());
        }
        Node::CXDirective { attrs, anchor, items } => {
            out.push(0x0A);
            cnt16(out, attrs.len(), "a directive's attribute count");
            for a in attrs { enc_attr(out, a); }
            // (format version 4) — directive `&anchor` + nested
            // children (cx-core-data:spec/03-approved/core/schema.md §8 standalone fragment form).
            enc_optstr(out, anchor.as_deref());
            cnt16(out, items.len(), "a directive's child count");
            for it in items { enc_node(out, it); }
        }
        Node::BlockContent(items) => {
            out.push(0x0C);
            cnt16(out, items.len(), "a block's item count");
            for it in items { enc_node(out, it); }
        }
        Node::Interpolation { expr } => {
            // v3.5 [58] — `[?=EXPR]`.
            out.push(0x0D);
            enc_str(out, expr);
        }
        Node::EvalDirective { name, attrs, items } => {
            // v3.5 [59] — `[?Name attrs body]`.
            out.push(0x0E);
            enc_str(out, name);
            cnt16(out, attrs.len(), "an eval directive's attribute count");
            for a in attrs { enc_attr(out, a); }
            cnt16(out, items.len(), "an eval directive's item count");
            for it in items { enc_node(out, it); }
        }
        Node::SequenceNode(items) => {
            // more than 65,535 items: the wide tag 0x1A (v11)
            let wide = items.len() > WIDE_COUNT;
            out.push(if wide { 0x1A } else { 0x0F });
            cnt(out, items.len(), wide);
            for it in items { enc_node(out, it); }
        }
        Node::ArrayNode(items) => {
            // more than 65,535 items: the wide tag 0x1B (v11)
            let wide = items.len() > WIDE_COUNT;
            out.push(if wide { 0x1B } else { 0x10 });
            cnt(out, items.len(), wide);
            for it in items { enc_node(out, it); }
        }
        Node::MapNode(entries) => {
            // more than 65,535 entries: the wide tag 0x1C (v11)
            let wide = entries.len() > WIDE_COUNT;
            out.push(if wide { 0x1C } else { 0x11 });
            cnt(out, entries.len(), wide);
            for e in entries {
                match (&e.decl, &e.value) {
                    (Some(kind), _) => {
                        // v10: a declaration-only entry — `+decl:<kind>` on
                        // the key type, the value the inert null placeholder
                        enc_str(out, &format!("{}+decl:{}", e.key_type, kind));
                        enc_str(out, &scalar_value_str(&e.key_value));
                        out.push(0x03);
                        enc_str(out, "null");
                        enc_str(out, "null");
                    }
                    (None, Some(v)) => {
                        enc_str(out, &e.key_type);
                        enc_str(out, &scalar_value_str(&e.key_value));
                        enc_node(out, v);
                    }
                    (None, None) => panic!("ast_bin: a map entry with neither a value nor a declared kind (ast-bin.md §4.3)"),
                }
            }
        }
        Node::PathNode(p) => enc_path_node(out, p),
        Node::MatchNode(m) => enc_match_node(out, m),
        Node::ModifyNode(m) => enc_modify_node(out, m),
        Node::IteratorNode(it) => {
            out.push(0x16);
            out.push(it.source_kind);
            out.push(u8::from(it.single_use));
            cnt16(out, it.source_args.len(), "an iterator's argument count");
            for a in &it.source_args { enc_node(out, a); }
        }
        Node::HoleNode(name) => { out.push(0x18); enc_str(out, name); }
        Node::DoctypeDecl { .. } => {
            // DTD nodes aren't round-tripped by bindings; emit 0xFF skip.
            out.push(0xFF);
        }
    }
}

/// The extensions a document's nodes need (ast-bin.md §2): a wide container,
/// a declaration-only map entry, a table record, a path / match / modify.
#[derive(Default)]
struct Features { wide: bool, decl: bool, table: bool, v8: bool }

impl Features {
    fn scan(&mut self, nodes: &[Node]) {
        for n in nodes {
            match n {
                Node::Element(e) => {
                    let mut children = e.items.len();
                    if let Some(t) = &e.table {
                        self.table = true;
                        children += 1;
                        for row in &t.rows { self.scan(row); }
                    }
                    if e.attrs.len() > WIDE_COUNT || children > WIDE_COUNT { self.wide = true; }
                    self.scan(&e.items);
                }
                Node::SequenceNode(items) | Node::ArrayNode(items) => {
                    if items.len() > WIDE_COUNT { self.wide = true; }
                    self.scan(items);
                }
                Node::MapNode(entries) => {
                    if entries.len() > WIDE_COUNT { self.wide = true; }
                    for e in entries {
                        if e.decl.is_some() { self.decl = true; }
                        if let Some(v) = &e.value { self.scan(std::slice::from_ref(v)); }
                    }
                }
                Node::CXDirective { items, .. } | Node::BlockContent(items) | Node::EvalDirective { items, .. } => self.scan(items),
                Node::IteratorNode(it) => self.scan(&it.source_args),
                Node::PathNode(_) | Node::MatchNode(_) | Node::ModifyNode(_) => self.v8 = true,
                _ => {}
            }
        }
    }
}

/// Encode a Document to a FRAMED [u32 LE size][payload] binary AST
/// buffer suitable for direct hand-off to cx_ast_bin_to_<format>.
pub fn encode_ast(doc: &Document) -> Vec<u8> {
    let mut payload = Vec::new();
    // the lowest version byte that carries the document (ast-bin.md §2): 11
    // when a container holds more than 65,535 children or the document more
    // than 65,535 prolog / top-level nodes (cx-core-data#84; u32 document
    // counts), 10 when a map holds a declaration-only entry, else 6 — the
    // common envelope (collection literals)
    let mut f = Features::default();
    f.scan(&doc.prolog);
    f.scan(&doc.elements);
    let v11 = f.wide || doc.prolog.len() > WIDE_COUNT || doc.elements.len() > WIDE_COUNT;
    payload.push(if v11 { 11 } else if f.decl { 10 } else if f.table { 9 } else if f.v8 { 8 } else { 6 });
    cnt(&mut payload, doc.prolog.len(), v11);
    for n in &doc.prolog { enc_node(&mut payload, n); }
    cnt(&mut payload, doc.elements.len(), v11);
    for n in &doc.elements { enc_node(&mut payload, n); }
    let mut out = Vec::with_capacity(4 + payload.len());
    enc_u32(&mut out, payload.len() as u32);
    out.extend_from_slice(&payload);
    out
}
