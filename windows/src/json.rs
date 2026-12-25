use std::collections::BTreeMap;

/// Minimal zero-dependency RFC 8259 JSON parser & serializer for Windows standalone binary.
#[derive(Debug, Clone, PartialEq)]
pub enum JVal {
    Null,
    Bool(bool),
    Num(f64),
    Str(String),
    Arr(Vec<JVal>),
    Obj(BTreeMap<String, JVal>),
}

impl JVal {
    pub fn as_str(&self) -> Option<&str> {
        if let JVal::Str(s) = self { Some(s) } else { None }
    }
    pub fn as_f64(&self) -> Option<f64> {
        if let JVal::Num(n) = self { Some(*n) } else { None }
    }
    pub fn as_i64(&self) -> Option<i64> {
        self.as_f64().map(|n| n as i64)
    }
    pub fn as_u64(&self) -> Option<u64> {
        self.as_f64().map(|n| n as u64)
    }
    pub fn as_bool(&self) -> Option<bool> {
        if let JVal::Bool(b) = self { Some(*b) } else { None }
    }
    pub fn as_arr(&self) -> Option<&[JVal]> {
        if let JVal::Arr(a) = self { Some(a) } else { None }
    }
    pub fn as_obj(&self) -> Option<&BTreeMap<String, JVal>> {
        if let JVal::Obj(m) = self { Some(m) } else { None }
    }
    pub fn get(&self, k: &str) -> Option<&JVal> {
        self.as_obj().and_then(|m| m.get(k))
    }
    pub fn get_str(&self, k: &str) -> &str {
        self.get(k).and_then(|v| v.as_str()).unwrap_or("")
    }
    pub fn get_f64(&self, k: &str) -> f64 {
        self.get(k).and_then(|v| v.as_f64()).unwrap_or(0.0)
    }
    pub fn get_i64(&self, k: &str) -> i64 {
        self.get(k).and_then(|v| v.as_i64()).unwrap_or(0)
    }
    pub fn get_bool(&self, k: &str) -> bool {
        self.get(k).and_then(|v| v.as_bool()).unwrap_or(false)
    }

    pub fn obj(pairs: Vec<(&str, JVal)>) -> JVal {
        let mut m = BTreeMap::new();
        for (k, v) in pairs {
            m.insert(k.to_string(), v);
        }
        JVal::Obj(m)
    }

    pub fn to_json(&self) -> String {
        let mut out = String::new();
        self.write_json(&mut out);
        out
    }

    fn write_json(&self, out: &mut String) {
        match self {
            JVal::Null => out.push_str("null"),
            JVal::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
            JVal::Num(n) => {
                if n.is_finite() {
                    if n.fract() == 0.0 && *n >= (i64::MIN as f64) && *n <= (i64::MAX as f64) {
                        out.push_str(&format!("{}", *n as i64));
                    } else {
                        out.push_str(&format!("{}", n));
                    }
                } else {
                    out.push_str("0");
                }
            }
            JVal::Str(s) => write_escaped(s, out),
            JVal::Arr(arr) => {
                out.push('[');
                for (i, v) in arr.iter().enumerate() {
                    if i > 0 { out.push(','); }
                    v.write_json(out);
                }
                out.push(']');
            }
            JVal::Obj(map) => {
                out.push('{');
                for (i, (k, v)) in map.iter().enumerate() {
                    if i > 0 { out.push(','); }
                    write_escaped(k, out);
                    out.push(':');
                    v.write_json(out);
                }
                out.push('}');
            }
        }
    }
}

pub fn write_escaped(s: &str, out: &mut String) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

pub fn parse_json(src: &str) -> Result<JVal, String> {
    let mut p = Parser { b: src.as_bytes(), i: 0 };
    let v = p.parse_val()?;
    p.skip_ws();
    Ok(v)
}

struct Parser<'a> {
    b: &'a [u8],
    i: usize,
}

impl<'a> Parser<'a> {
    fn skip_ws(&mut self) {
        while self.i < self.b.len() {
            match self.b[self.i] {
                b' ' | b'\n' | b'\r' | b'\t' => self.i += 1,
                _ => break,
            }
        }
    }

    fn peek(&self) -> Option<u8> {
        self.b.get(self.i).copied()
    }

    fn parse_val(&mut self) -> Result<JVal, String> {
        self.skip_ws();
        let c = self.peek().ok_or_else(|| "Unexpected EOF in JSON".to_string())?;
        match c {
            b'{' => self.parse_obj(),
            b'[' => self.parse_arr(),
            b'"' => self.parse_str().map(JVal::Str),
            b't' => { self.expect_lit(b"true")?; Ok(JVal::Bool(true)) }
            b'f' => { self.expect_lit(b"false")?; Ok(JVal::Bool(false)) }
            b'n' => { self.expect_lit(b"null")?; Ok(JVal::Null) }
            b'-' | b'0'..=b'9' => self.parse_num(),
            _ => Err(format!("Unexpected JSON char '{}' @ {}", c as char, self.i)),
        }
    }

    fn expect_lit(&mut self, lit: &[u8]) -> Result<(), String> {
        if self.b.get(self.i..self.i + lit.len()) == Some(lit) {
            self.i += lit.len();
            Ok(())
        } else {
            Err(format!("Expected {:?} @ {}", std::str::from_utf8(lit), self.i))
        }
    }

    fn parse_obj(&mut self) -> Result<JVal, String> {
        self.i += 1; // '{'
        let mut map = BTreeMap::new();
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.i += 1;
            return Ok(JVal::Obj(map));
        }
        loop {
            self.skip_ws();
            let key = self.parse_str()?;
            self.skip_ws();
            if self.peek() != Some(b':') { return Err(format!("Expected ':' @ {}", self.i)); }
            self.i += 1;
            let val = self.parse_val()?;
            map.insert(key, val);
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.i += 1,
                Some(b'}') => { self.i += 1; break; }
                _ => return Err(format!("Expected ',' or '}}' @ {}", self.i)),
            }
        }
        Ok(JVal::Obj(map))
    }

    fn parse_arr(&mut self) -> Result<JVal, String> {
        self.i += 1; // '['
        let mut arr = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.i += 1;
            return Ok(JVal::Arr(arr));
        }
        loop {
            let val = self.parse_val()?;
            arr.push(val);
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.i += 1,
                Some(b']') => { self.i += 1; break; }
                _ => return Err(format!("Expected ',' or ']' @ {}", self.i)),
            }
        }
        Ok(JVal::Arr(arr))
    }

    fn parse_str(&mut self) -> Result<String, String> {
        if self.peek() != Some(b'"') { return Err(format!("Expected '\"' @ {}", self.i)); }
        self.i += 1;
        let mut out = String::new();
        while self.i < self.b.len() {
            let c = self.b[self.i];
            if c == b'"' {
                self.i += 1;
                return Ok(out);
            }
            if c == b'\\' {
                self.i += 1;
                let esc = *self.b.get(self.i).ok_or_else(|| "EOF in escape".to_string())?;
                self.i += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\u{0008}'),
                    b'f' => out.push('\u{000C}'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => {
                        let hex = self.b.get(self.i..self.i + 4).ok_or_else(|| "Short \\u".to_string())?;
                        let code = u16::from_str_radix(std::str::from_utf8(hex).map_err(|_| "Bad hex")?, 16)
                            .map_err(|_| "Bad \\u hex")?;
                        self.i += 4;
                        if (0xD800..=0xDBFF).contains(&code)
                            && self.b.get(self.i..self.i + 2) == Some(b"\\u")
                        {
                            self.i += 2;
                            let hex2 = self.b.get(self.i..self.i + 4).ok_or_else(|| "Short surrogate".to_string())?;
                            let low = u16::from_str_radix(std::str::from_utf8(hex2).map_err(|_| "Bad hex")?, 16)
                                .map_err(|_| "Bad surrogate hex")?;
                            self.i += 4;
                            let cp = 0x10000 + (((code as u32 - 0xD800) << 10) | (low as u32 - 0xDC00));
                            if let Some(ch) = char::from_u32(cp) { out.push(ch); }
                        } else if let Some(ch) = char::from_u32(code as u32) {
                            out.push(ch);
                        }
                    }
                    _ => out.push(esc as char),
                }
            } else {
                // Fast UTF-8 slice until next '"' or '\\'
                let start = self.i;
                while self.i < self.b.len() && self.b[self.i] != b'"' && self.b[self.i] != b'\\' {
                    self.i += 1;
                }
                let s = std::str::from_utf8(&self.b[start..self.i]).map_err(|_| "Invalid UTF-8")?;
                out.push_str(s);
            }
        }
        Err("Unterminated JSON string".to_string())
    }

    fn parse_num(&mut self) -> Result<JVal, String> {
        let start = self.i;
        if self.peek() == Some(b'-') { self.i += 1; }
        while let Some(c) = self.peek() {
            if c.is_ascii_digit() || c == b'.' || c == b'e' || c == b'E' || c == b'+' || c == b'-' {
                self.i += 1;
            } else {
                break;
            }
        }
        let s = std::str::from_utf8(&self.b[start..self.i]).map_err(|_| "Bad num")?;
        let n: f64 = s.parse().map_err(|_| format!("Invalid number '{}'", s))?;
        Ok(JVal::Num(n))
    }
}
