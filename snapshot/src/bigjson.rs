//! Parse JSON documents that contain integers beyond f64 precision (written as bare numbers):
//! every numeric literal is turned into a string before parsing, so no digit is lost.
use anyhow::Result;
use serde_json::Value;

pub fn parse(text: &str) -> Result<Value> {
    let b = text.as_bytes();
    let mut out: Vec<u8> = Vec::with_capacity(text.len() + text.len() / 8);
    let (mut i, mut in_str) = (0, false);
    while i < b.len() {
        let c = b[i];
        if in_str {
            out.push(c);
            if c == b'\\' && i + 1 < b.len() {
                out.push(b[i + 1]);
                i += 2;
                continue;
            }
            if c == b'"' {
                in_str = false;
            }
            i += 1;
        } else if c == b'"' {
            in_str = true;
            out.push(b'"');
            i += 1;
        } else if c == b'-' || c.is_ascii_digit() {
            let s = i;
            i += 1;
            while i < b.len() && (b[i].is_ascii_digit() || matches!(b[i], b'.' | b'e' | b'E' | b'+' | b'-')) {
                i += 1;
            }
            out.push(b'"');
            out.extend_from_slice(&b[s..i]);
            out.push(b'"');
        } else {
            out.push(c);
            i += 1;
        }
    }
    Ok(serde_json::from_slice(&out)?)
}
