//! Output formatting of the tool's JSON and text files (stable, so outputs of different runs can be diffed):
//!   * `json.dump(obj, f, indent=1)`            -> [`J::dump_indent`]
//!   * `json.dumps(obj)` (", " and ": ")        -> [`dumps_value`]
//!   * `str(dict)` / `repr(...)` of RPC errors  -> [`repr_value`]
use num_bigint::BigInt;
use serde_json::Value;
use std::fmt::Write;

/// A JSON document with arbitrary-precision integers and ordered objects.
#[derive(Clone, Debug)]
pub enum J {
    Null,
    Bool(bool),
    Int(BigInt),
    Str(String),
    Arr(Vec<J>),
    Obj(Vec<(String, J)>),
}

impl J {
    pub fn int<T: Into<BigInt>>(v: T) -> J {
        J::Int(v.into())
    }
    pub fn str<S: Into<String>>(s: S) -> J {
        J::Str(s.into())
    }
    pub fn obj() -> ObjBuilder {
        ObjBuilder(Vec::new())
    }

    /// `json.dump(self, f, indent=1)` (no trailing newline).
    pub fn dump_indent(&self) -> String {
        let mut s = String::new();
        self.write_indent(&mut s, 1, 0);
        s
    }

    fn write_indent(&self, s: &mut String, ind: usize, lvl: usize) {
        match self {
            J::Null => s.push_str("null"),
            J::Bool(b) => s.push_str(if *b { "true" } else { "false" }),
            J::Int(i) => write!(s, "{i}").unwrap(),
            J::Str(t) => escape(s, t),
            J::Arr(a) => {
                if a.is_empty() {
                    s.push_str("[]");
                    return;
                }
                s.push('[');
                for (n, x) in a.iter().enumerate() {
                    if n > 0 {
                        s.push(',');
                    }
                    newline(s, ind * (lvl + 1));
                    x.write_indent(s, ind, lvl + 1);
                }
                newline(s, ind * lvl);
                s.push(']');
            }
            J::Obj(o) => {
                if o.is_empty() {
                    s.push_str("{}");
                    return;
                }
                s.push('{');
                for (n, (k, x)) in o.iter().enumerate() {
                    if n > 0 {
                        s.push(',');
                    }
                    newline(s, ind * (lvl + 1));
                    escape(s, k);
                    s.push_str(": ");
                    x.write_indent(s, ind, lvl + 1);
                }
                newline(s, ind * lvl);
                s.push('}');
            }
        }
    }
}

pub struct ObjBuilder(Vec<(String, J)>);
impl ObjBuilder {
    pub fn kv(mut self, k: &str, v: J) -> Self {
        self.0.push((k.to_string(), v));
        self
    }
    pub fn push(&mut self, k: &str, v: J) {
        self.0.push((k.to_string(), v));
    }
    pub fn build(self) -> J {
        J::Obj(self.0)
    }
}

fn newline(s: &mut String, n: usize) {
    s.push('\n');
    for _ in 0..n {
        s.push(' ');
    }
}

/// JSON string escaping with non-ASCII characters as \u escapes.
pub fn escape(s: &mut String, t: &str) {
    s.push('"');
    for c in t.chars() {
        match c {
            '"' => s.push_str("\\\""),
            '\\' => s.push_str("\\\\"),
            '\n' => s.push_str("\\n"),
            '\r' => s.push_str("\\r"),
            '\t' => s.push_str("\\t"),
            '\u{8}' => s.push_str("\\b"),
            '\u{c}' => s.push_str("\\f"),
            c if (c as u32) < 0x20 || (c as u32) > 0x7e => {
                let mut b = [0u16; 2];
                for u in c.encode_utf16(&mut b) {
                    write!(s, "\\u{:04x}", u).unwrap();
                }
            }
            c => s.push(c),
        }
    }
    s.push('"');
}

/// `json.dumps(v)` with default separators (", ", ": "), preserving object key order.
pub fn dumps_value(v: &Value) -> String {
    let mut s = String::new();
    dumps_into(&mut s, v);
    s
}

fn dumps_into(s: &mut String, v: &Value) {
    match v {
        Value::Null => s.push_str("null"),
        Value::Bool(b) => s.push_str(if *b { "true" } else { "false" }),
        Value::Number(n) => write!(s, "{n}").unwrap(),
        Value::String(t) => escape(s, t),
        Value::Array(a) => {
            s.push('[');
            for (i, x) in a.iter().enumerate() {
                if i > 0 {
                    s.push_str(", ");
                }
                dumps_into(s, x);
            }
            s.push(']');
        }
        Value::Object(o) => {
            s.push('{');
            for (i, (k, x)) in o.iter().enumerate() {
                if i > 0 {
                    s.push_str(", ");
                }
                escape(s, k);
                s.push_str(": ");
                dumps_into(s, x);
            }
            s.push('}');
        }
    }
}

/// repr-style text of a parsed JSON value (single-quoted strings, used for RPC error texts).
pub fn repr_value(v: &Value) -> String {
    let mut s = String::new();
    repr_into(&mut s, v);
    s
}

fn repr_into(s: &mut String, v: &Value) {
    match v {
        Value::Null => s.push_str("None"),
        Value::Bool(b) => s.push_str(if *b { "True" } else { "False" }),
        Value::Number(n) => write!(s, "{n}").unwrap(),
        Value::String(t) => s.push_str(&repr_str(t)),
        Value::Array(a) => {
            s.push('[');
            for (i, x) in a.iter().enumerate() {
                if i > 0 {
                    s.push_str(", ");
                }
                repr_into(s, x);
            }
            s.push(']');
        }
        Value::Object(o) => {
            s.push('{');
            for (i, (k, x)) in o.iter().enumerate() {
                if i > 0 {
                    s.push_str(", ");
                }
                s.push_str(&repr_str(k));
                s.push_str(": ");
                repr_into(s, x);
            }
            s.push('}');
        }
    }
}

/// repr-style quoting of a string.
pub fn repr_str(t: &str) -> String {
    let q = if t.contains('\'') && !t.contains('"') { '"' } else { '\'' };
    let mut s = String::new();
    s.push(q);
    for c in t.chars() {
        match c {
            '\\' => s.push_str("\\\\"),
            '\n' => s.push_str("\\n"),
            '\r' => s.push_str("\\r"),
            '\t' => s.push_str("\\t"),
            c if c == q => {
                s.push('\\');
                s.push(c);
            }
            c if (c as u32) < 0x20 || c as u32 == 0x7f => write!(s, "\\x{:02x}", c as u32).unwrap(),
            c => s.push(c),
        }
    }
    s.push(q);
    s
}

/// Integer with thousands separators.
pub fn commas<T: std::fmt::Display>(x: T) -> String {
    let t = x.to_string();
    let (sign, digits) = if let Some(d) = t.strip_prefix('-') { ("-", d) } else { ("", t.as_str()) };
    let mut out = String::new();
    for (i, c) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i) % 3 == 0 {
            out.push(',');
        }
        out.push(c);
    }
    format!("{sign}{out}")
}

/// Float with thousands separators and N decimals.
pub fn commas_f(x: f64, decimals: usize) -> String {
    let t = format!("{:.*}", decimals, x);
    let (int, frac) = match t.split_once('.') {
        Some((a, b)) => (a.to_string(), format!(".{b}")),
        None => (t.clone(), String::new()),
    };
    let (sign, digits) = if let Some(d) = int.strip_prefix('-') { ("-", d.to_string()) } else { ("", int) };
    format!("{sign}{}{frac}", commas(digits))
}

/// BigInt -> f64 (for display only).
pub fn to_f64(x: &BigInt) -> f64 {
    x.to_string().parse::<f64>().unwrap_or(f64::NAN)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn indent_format() {
        let j = J::obj()
            .kv("a", J::int(1))
            .kv("b", J::Arr(vec![J::int(1), J::Str("x".into())]))
            .kv("c", J::Arr(vec![]))
            .kv("d", J::obj().build())
            .kv("e", J::obj().kv("f", J::Null).build())
            .build();
        assert_eq!(j.dump_indent(), "{\n \"a\": 1,\n \"b\": [\n  1,\n  \"x\"\n ],\n \"c\": [],\n \"d\": {},\n \"e\": {\n  \"f\": null\n }\n}");
    }
    #[test]
    fn repr_format() {
        let v: Value = serde_json::from_str(r#"{"code": -32603, "message": "it's", "data": null}"#).unwrap();
        assert_eq!(repr_value(&v), r#"{'code': -32603, 'message': "it's", 'data': None}"#);
        assert_eq!(commas(1234567), "1,234,567");
        assert_eq!(commas(-12), "-12");
        assert_eq!(commas_f(1234.5678, 6), "1,234.567800");
    }
}
