//! Binding-API parity driver — Rust.
//!
//! Reads one JSON fixture object on stdin (see
//! `scripts/compile_binding_api_fixtures.cx`) and executes it through
//! the Layer-1 surface in `cxlib::code`.
//!
//! Output protocol matches `lang/python/cmd/binding_api_driver.py`.

use std::collections::HashMap;
use std::io::{self, Read};
use std::sync::mpsc;
use std::thread;

use cxlib::ast as cx_ast;
use cxlib::code::{Doc, Node};
use serde_json::Value as Json;

// ── tagged value ─────────────────────────────────────────────────────────────

#[derive(Debug, Clone)]
enum Val {
    Null,
    Raw(String),         // canonical-CX text (Doc.bytes / hash / eval result)
    Str(String),         // CX string scalar — renders with quotes
    Int(i64),
    Float(f64),
    Bool(bool),
    Doc(Doc),
    Node(Node),
    NodeList(Vec<Node>),
    Attrs(Vec<(String, serde_json::Value)>),
    Action { name: String, args: Vec<Val> },
    LambdaCx(String),
}

#[derive(Debug)]
struct EvalErr(String);

fn extract_code(msg: &str) -> String {
    // Find a CXERnnnn substring.
    let bytes = msg.as_bytes();
    let mut i = 0usize;
    while i + 8 <= bytes.len() {
        if &bytes[i..i + 4] == b"CXER" {
            let mut all_digits = true;
            for j in 4..8 {
                if !bytes[i + j].is_ascii_digit() {
                    all_digits = false;
                    break;
                }
            }
            if all_digits {
                return String::from_utf8_lossy(&bytes[i..i + 8]).to_string();
            }
        }
        i += 1;
    }
    "UNKNOWN-ERROR".to_string()
}

// ── rendering ────────────────────────────────────────────────────────────────

fn render_string(s: &str) -> String {
    let mut esc = String::with_capacity(s.len() + 2);
    esc.push('"');
    for c in s.chars() {
        match c {
            '\\' => esc.push_str("\\\\"),
            '"' => esc.push_str("\\\""),
            _ => esc.push(c),
        }
    }
    esc.push('"');
    esc
}

fn render_node(n: &Node) -> String {
    // Wrap the underlying Element in a transient Document for canonical
    // emission. Matches Python / Go / V driver behavior.
    let el = n.element().clone();
    let doc = cx_ast::Document {
        prolog: Vec::new(),
        elements: vec![cx_ast::Node::Element(el)],
    };
    doc.to_cx().trim_end_matches('\n').to_string()
}

fn render_serde_value(v: &serde_json::Value) -> String {
    match v {
        serde_json::Value::Null => "()".to_string(),
        serde_json::Value::Bool(b) => if *b { "true".into() } else { "false".into() },
        serde_json::Value::Number(n) => {
            if let Some(i) = n.as_i64() { return i.to_string(); }
            if let Some(f) = n.as_f64() {
                if f == (f as i64) as f64 { return (f as i64).to_string(); }
                return f.to_string();
            }
            n.to_string()
        }
        serde_json::Value::String(s) => render_string(s),
        serde_json::Value::Array(arr) => {
            let parts: Vec<String> = arr.iter().map(render_serde_value).collect();
            parts.join("\n")
        }
        serde_json::Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            let parts: Vec<String> = keys.iter()
                .map(|k| format!("{}: {}", k, render_serde_value(&map[*k])))
                .collect();
            format!("{{{}}}", parts.join(", "))
        }
    }
}

fn render_top(v: &Val) -> String {
    match v {
        Val::Null => "()".into(),
        Val::Raw(s) => s.clone(),
        Val::Str(s) => render_string(s),
        Val::Int(i) => i.to_string(),
        Val::Float(f) => {
            if *f == (*f as i64) as f64 { (*f as i64).to_string() } else { f.to_string() }
        }
        Val::Bool(b) => if *b { "true".into() } else { "false".into() },
        Val::Doc(d) => {
            let s = String::from_utf8_lossy(&d.bytes()).into_owned();
            s.trim_end_matches('\n').to_string()
        }
        Val::Node(n) => render_node(n),
        Val::NodeList(ns) => ns.iter().map(render_node).collect::<Vec<_>>().join("\n"),
        Val::Attrs(pairs) => {
            let mut sorted = pairs.clone();
            sorted.sort_by(|a, b| a.0.cmp(&b.0));
            let parts: Vec<String> = sorted.iter()
                .map(|(k, v)| format!("{}: {}", k, render_serde_value(v)))
                .collect();
            format!("{{{}}}", parts.join(", "))
        }
        Val::Action { .. } => render_action(v),
        Val::LambdaCx(s) => s.clone(),
    }
}

fn action_keyword(name: &str) -> String {
    match name {
        "Set" => "set", "Delete" => "delete", "Rename" => "rename",
        "SetAttr" => "set-attr", "DeleteAttr" => "delete-attr",
        "Append" => "append", "Prepend" => "prepend",
        "InsertBefore" => "insert-before", "InsertAfter" => "insert-after",
        "Replace" => "replace", "Using" => "using",
        _ => return name.to_lowercase(),
    }.to_string()
}

fn is_ident(s: &str) -> bool {
    !s.is_empty()
        && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
}

fn render_action(v: &Val) -> String {
    if let Val::Action { name, args } = v {
        let kw = action_keyword(name);
        let mut parts = vec![format!("[{}", kw)];
        for a in args {
            let s = match a {
                Val::LambdaCx(src) => src.clone(),
                Val::Str(s) => {
                    if kw == "rename" && is_ident(s) { s.clone() }
                    else if matches!(kw.as_str(), "append" | "prepend" | "insert-before" | "insert-after" | "replace")
                        && s.starts_with('[') { s.clone() }
                    else { render_string(s) }
                }
                Val::Bool(b) => if *b { "true".into() } else { "false".into() },
                Val::Int(i) => i.to_string(),
                Val::Float(f) => f.to_string(),
                _ => "?".into(),
            };
            parts.push(s);
        }
        format!("{}]", parts.join(" "))
    } else { String::new() }
}

// ── evaluator ────────────────────────────────────────────────────────────────

fn eval(op: &Json, doc: &Option<Doc>, env: &HashMap<String, Val>) -> Result<Val, EvalErr> {
    let m = op.as_object().ok_or_else(|| EvalErr("op not object".into()))?;
    let kind = m.get("kind").and_then(|v| v.as_str()).unwrap_or("");
    match kind {
        "doc_ref" => doc.clone().map(Val::Doc).ok_or_else(|| EvalErr("CXER0100".into())),
        "str" => Ok(Val::Str(m.get("value").and_then(|v| v.as_str()).unwrap_or("").to_string())),
        "num" => {
            let s = m.get("value").and_then(|v| v.as_str()).unwrap_or("0");
            if s.contains('.') {
                Ok(Val::Float(s.parse::<f64>().unwrap_or(0.0)))
            } else {
                Ok(Val::Int(s.parse::<i64>().unwrap_or(0)))
            }
        }
        "bool" => Ok(Val::Bool(m.get("value").and_then(|v| v.as_bool()).unwrap_or(false))),
        "action" => {
            let name = m.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let mut args = Vec::new();
            if let Some(arr) = m.get("args").and_then(|v| v.as_array()) {
                for a in arr { args.push(eval(a, doc, env)?); }
            }
            Ok(Val::Action { name, args })
        }
        "lambda_cx" => {
            let src = m.get("source").and_then(|v| v.as_str()).unwrap_or("").to_string();
            Ok(Val::LambdaCx(src))
        }
        "method" => {
            let target_op = m.get("target").ok_or_else(|| EvalErr("missing target".into()))?;
            let target = eval(target_op, doc, env)?;
            let method = m.get("method").and_then(|v| v.as_str()).unwrap_or("");
            let mut args = Vec::new();
            if let Some(arr) = m.get("args").and_then(|v| v.as_array()) {
                for a in arr { args.push(eval(a, doc, env)?); }
            }
            dispatch(target, method, args)
        }
        "var" => {
            let name = m.get("name").and_then(|v| v.as_str()).unwrap_or("");
            env.get(name).cloned().ok_or_else(|| EvalErr(format!("UNDEFINED-VAR-{}", name)))
        }
        "eq" => {
            let left_op = m.get("left").ok_or_else(|| EvalErr("missing left".into()))?;
            let right_op = m.get("right").ok_or_else(|| EvalErr("missing right".into()))?;
            let lhs = eval(left_op, doc, env)?;
            let rhs = eval(right_op, doc, env)?;
            Ok(Val::Bool(eq_values(&lhs, &rhs)))
        }
        "block" => {
            let bindings = m.get("bindings").and_then(|v| v.as_array())
                .ok_or_else(|| EvalErr("block missing bindings".into()))?;
            let result_name = m.get("result").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let mut block_env: HashMap<String, Val> = env.clone();
            for b in bindings {
                let bo = b.as_object().ok_or_else(|| EvalErr("binding not object".into()))?;
                let name = bo.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
                let op_node = bo.get("op").ok_or_else(|| EvalErr("binding missing op".into()))?;
                let v = eval(op_node, doc, &block_env)?;
                block_env.insert(name, v);
            }
            block_env.remove(&result_name).ok_or_else(|| EvalErr(format!("UNKNOWN-RESULT-{}", result_name)))
        }
        "spawn" => {
            let body = m.get("body").ok_or_else(|| EvalErr("spawn missing body".into()))?.clone();
            let doc_clone = doc.clone();
            let env_clone = env.clone();
            let (tx, rx) = mpsc::channel();
            thread::spawn(move || {
                let r = eval(&body, &doc_clone, &env_clone);
                let _ = tx.send(r);
            });
            rx.recv().map_err(|e| EvalErr(format!("spawn-recv: {}", e)))?
        }
        _ => Err(EvalErr(format!("UNKNOWN-OP-{}", kind))),
    }
}

fn eq_values(a: &Val, b: &Val) -> bool {
    // Unwrap raw scalars (bytes/hash output) so string-equal works.
    let render = |v: &Val| -> String {
        match v {
            Val::Raw(s) => s.clone(),
            Val::Str(s) => s.clone(),
            Val::Int(i) => i.to_string(),
            Val::Float(f) => f.to_string(),
            Val::Bool(b) => if *b { "true".into() } else { "false".into() },
            other => render_top(other),
        }
    };
    render(a) == render(b)
}

fn dispatch(target: Val, method: &str, args: Vec<Val>) -> Result<Val, EvalErr> {
    match target {
        Val::Doc(d) => dispatch_doc(d, method, args),
        Val::Node(n) => dispatch_node(&n, method, args),
        Val::NodeList(ns) => {
            if method == "count" { Ok(Val::Int(ns.len() as i64)) }
            else { Err(EvalErr(format!("UNKNOWN-LIST-METHOD-{}", method))) }
        }
        Val::Null => Err(EvalErr("CXER0100".into())),
        _ => Err(EvalErr(format!("UNKNOWN-TARGET-{}", method))),
    }
}

fn map_err(r: Result<Val, String>) -> Result<Val, EvalErr> {
    r.map_err(|e| EvalErr(extract_code(&e)))
}

fn dispatch_doc(d: Doc, method: &str, args: Vec<Val>) -> Result<Val, EvalErr> {
    match method {
        "bytes" => {
            let s = String::from_utf8_lossy(&d.bytes()).into_owned();
            Ok(Val::Raw(s.trim_end_matches('\n').to_string()))
        }
        "hash" => {
            let h = d.hash().map_err(|e| EvalErr(extract_code(&e)))?;
            Ok(Val::Raw(h))
        }
        "equals" => {
            let other = match args.into_iter().next() {
                Some(Val::Doc(o)) => o,
                _ => return Err(EvalErr("CXER0100".into())),
            };
            let b = d.equals(&other).map_err(|e| EvalErr(extract_code(&e)))?;
            Ok(Val::Bool(b))
        }
        "eval" => {
            let code = match args.into_iter().next() {
                Some(Val::Str(s)) => s,
                _ => return Err(EvalErr("CXER0100".into())),
            };
            let s = d.eval(&code).map_err(|e| EvalErr(extract_code(&e)))?;
            Ok(Val::Raw(s.trim_end_matches('\n').to_string()))
        }
        "select_all" => {
            let cxpath = match args.into_iter().next() {
                Some(Val::Str(s)) => s,
                _ => return Err(EvalErr("CXER0100".into())),
            };
            let ns = d.select_all(&cxpath).map_err(|e| EvalErr(extract_code(&e)))?;
            Ok(Val::NodeList(ns))
        }
        "select" => {
            let cxpath = match args.into_iter().next() {
                Some(Val::Str(s)) => s,
                _ => return Err(EvalErr("CXER0100".into())),
            };
            match d.select(&cxpath).map_err(|e| EvalErr(extract_code(&e)))? {
                Some(n) => Ok(Val::Node(n)),
                None => Ok(Val::Null),
            }
        }
        "modify" => {
            let mut it = args.into_iter();
            let focus = match it.next() {
                Some(Val::Str(s)) => s,
                _ => return Err(EvalErr("CXER0100".into())),
            };
            let action = match it.next() {
                Some(act @ Val::Action { .. }) => render_action(&act),
                Some(Val::Str(s)) => s,
                _ => return Err(EvalErr("CXER0100".into())),
            };
            let nd = d.modify(&focus, &action).map_err(|e| EvalErr(extract_code(&e)))?;
            Ok(Val::Doc(nd))
        }
        "find_all" => {
            let name = match args.into_iter().next() {
                Some(Val::Str(s)) => s,
                _ => return Err(EvalErr("CXER0100".into())),
            };
            Ok(Val::NodeList(d.find_all(&name)))
        }
        "root" => Ok(d.root().map(Val::Node).unwrap_or(Val::Null)),
        "parse" => {
            let src = match args.into_iter().next() {
                Some(Val::Str(s)) => s,
                Some(Val::Raw(s)) => s,
                _ => return Err(EvalErr("CXER0100".into())),
            };
            let nd = Doc::parse(src.as_bytes()).map_err(|e| EvalErr(extract_code(&e)))?;
            Ok(Val::Doc(nd))
        }
        _ => Err(EvalErr(format!("UNKNOWN-DOC-METHOD-{}", method))),
    }
}

fn dispatch_node(n: &Node, method: &str, args: Vec<Val>) -> Result<Val, EvalErr> {
    match method {
        "name" => Ok(Val::Str(n.name().to_string())),
        "attr" => {
            let name = match args.into_iter().next() {
                Some(Val::Str(s)) => s,
                _ => return Err(EvalErr("CXER0100".into())),
            };
            Ok(match n.attr(&name) {
                None => Val::Null,
                Some(serde_json::Value::String(s)) => Val::Str(s),
                Some(serde_json::Value::Bool(b)) => Val::Bool(b),
                Some(serde_json::Value::Number(num)) => {
                    if let Some(i) = num.as_i64() { Val::Int(i) }
                    else if let Some(f) = num.as_f64() { Val::Float(f) }
                    else { Val::Null }
                }
                Some(_) => Val::Null,
            })
        }
        "attrs" => Ok(Val::Attrs(n.attrs())),
        "children" => Ok(Val::NodeList(n.children())),
        "body" => {
            let v = n.body();
            Ok(match v {
                serde_json::Value::Null => Val::Null,
                serde_json::Value::Bool(b) => Val::Bool(b),
                serde_json::Value::String(s) => Val::Str(s),
                serde_json::Value::Number(num) => {
                    if let Some(i) = num.as_i64() { Val::Int(i) }
                    else if let Some(f) = num.as_f64() { Val::Float(f) }
                    else { Val::Null }
                }
                _ => Val::Null,
            })
        }
        "kind" => Ok(Val::Str(n.kind().to_string())),
        _ => Err(EvalErr(format!("UNKNOWN-NODE-METHOD-{}", method))),
    }
}

// ── main ─────────────────────────────────────────────────────────────────────

fn main() {
    let mut input = String::new();
    if io::stdin().read_to_string(&mut input).is_err() {
        eprintln!("ERR:NO-INPUT");
        std::process::exit(2);
    }
    if input.trim().is_empty() {
        eprintln!("ERR:NO-INPUT");
        std::process::exit(2);
    }
    let parsed: Json = match serde_json::from_str(&input) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("DRIVER-CRASH:{}", e);
            std::process::exit(2);
        }
    };
    let obj = match parsed.as_object() {
        Some(o) => o,
        None => {
            eprintln!("DRIVER-CRASH:input is not a JSON object");
            std::process::exit(2);
        }
    };
    let ops = obj.get("ops");
    if ops.map(|v| v.is_null()).unwrap_or(true) {
        println!("UNSUPPORTED");
        return;
    }
    let in_cx = obj.get("in_cx").and_then(|v| v.as_str()).unwrap_or("");
    let doc: Option<Doc> = if in_cx.is_empty() {
        None
    } else {
        match Doc::parse(in_cx.as_bytes()) {
            Ok(d) => Some(d),
            Err(e) => {
                println!("ERR:{}", extract_code(&e));
                return;
            }
        }
    };
    let env: HashMap<String, Val> = HashMap::new();
    match eval(ops.unwrap(), &doc, &env) {
        Ok(v) => println!("{}", render_top(&v)),
        Err(e) => println!("ERR:{}", e.0),
    }
}
