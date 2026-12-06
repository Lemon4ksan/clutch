// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Zero-copy byte slice scanning, line splitting, integer parsing, and formatting.
namespace clutch;

import std;

fn is_ascii_space(c: u8) -> bool {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

fn is_ascii_digit(c: u8) -> bool {
    return c >= '0' && c <= '9';
}

fn is_all_ascii_digits(s: const u8[:]) -> bool {
    guard s.len > 0 else { return false; }
    for c in s {
        if !is_ascii_digit(c) { return false; }
    }
    return true;
}

fn ascii_lower(c: u8) -> u8 {
    if c >= 'A' && c <= 'Z' {
        return c + 32;
    }
    return c;
}

inline fn hex_nibble(n: u8) -> u8 {
    let v = n & 0xF;
    if v < 10 {
        return '0' + v;
    }
    return 'a' + (v - 10);
}

fn set_bounded<B>(dst: B&, src: const u8[:]) -> bool {
    guard src.len <= dst.cap else { return false; }
    dst.clear();
    dst.append(src);
    return true;
}

fn slice_eq(a: const u8[:], b: const u8[:]) -> bool {
    return a == b;
}

fn slice_gt(a: const u8[:], b: const u8[:]) -> bool {
    let n = min(a.len, b.len);
    for i in n {
        if a[i] != b[i] {
            return a[i] > b[i];
        }
    }
    return a.len > b.len;
}

fn starts_with(s: const u8[:], p: const u8[:]) -> bool {
    guard s.len >= p.len else { return false; }
    return s[..p.len] == p;
}

fn ends_with(s: const u8[:], p: const u8[:]) -> bool {
    guard s.len >= p.len else { return false; }
    let start = s.len - p.len;
    guard start >= 0 && start <= s.len else { return false; }
    return s[start..] == p;
}

fn index_of_byte(s: const u8[:], b: u8) -> i64 {
    for i in s.len {
        if s[i] == b { return i; }
    }
    return -1;
}

fn last_index_of_byte(s: const u8[:], b: u8) -> i64 {
    var i: i64 = s.len - 1;
    while i >= 0 {
        if s[i] == b { return i; }
        i--;
    }
    return -1;
}

fn index_of(s: const u8[:], needle: const u8[:]) -> i64 {
    if needle.len == 0 { return 0; }
    var rem = s;
    var i: i64 = 0;
    while rem.len >= needle.len {
        if rem[..needle.len] == needle {
            return i;
        }
        rem = rem[1..];
        i++;
    }
    return -1;
}

fn trim_ascii(s: const u8[:]) -> const u8[:] {
    var cur = s;
    while cur.len > 0 && is_ascii_space(cur[0]) {
        cur = cur[1..];
    }
    while cur.len > 0 && is_ascii_space(cur[cur.len - 1]) {
        cur = cur[..cur.len - 1];
    }
    return cur;
}

// Splits `rem` at the first `delim`, preserving caller slice root provenance.
fn take_next_delim(rem: const u8[:], delim: u8) -> const u8[:], const u8[:] {
    let pos = index_of_byte(rem, delim);
    if pos >= 0 && pos < rem.len {
        return rem[..pos], rem[pos + 1..];
    }
    return rem, rem[rem.len..];
}

// Splits `rem` at `\n` and strips a trailing `\r`, preserving caller slice root provenance.
fn take_next_line(rem: const u8[:]) -> const u8[:], const u8[:] {
    var line, rest = take_next_delim(rem, '\n');
    if line.len > 0 && line[line.len - 1] == '\r' {
        line = line[..line.len - 1];
    }
    return line, rest;
}

fn parse_u64_exact(t: const u8[:]) -> u64, bool {
    guard t.len > 0 else { return 0, false; }
    var val: u64 = 0;
    for c in t {
        guard is_ascii_digit(c) else { return 0, false; }
        let digit = (c - '0') as u64;
        guard val <= (18446744073709551615 - digit) / 10 else { return 0, false; }
        val = val * 10 + digit;
    }
    return val, true;
}

fn parse_u64(s: const u8[:]) -> u64, bool {
    return parse_u64_exact(trim_ascii(s));
}

fn parse_i64(s: const u8[:]) -> i64, bool {
    let t = trim_ascii(s);
    guard t.len > 0 else { return 0, false; }
    var neg = false;
    var idx: i64 = 0;
    if t[0] == '-' {
        neg = true;
        idx = 1;
    } else if t[0] == '+' {
        idx = 1;
    }
    guard idx < t.len else { return 0, false; }
    let uval, ok = parse_u64_exact(t[idx..]);
    guard ok else { return 0, false; }
    if neg {
        guard uval <= 9223372036854775808 else { return 0, false; }
        return (0 - uval) as! i64, true;
    }
    guard uval <= 9223372036854775807 else { return 0, false; }
    return uval as i64, true;
}

fn append_u64<B>(out: B&, v: u64) {
    if v == 0 {
        out.push('0');
        return;
    }
    var tmp: u8[..24] = [];
    var cur = v;
    while cur > 0 {
        tmp.push(('0' + (cur % 10)) as u8);
        cur /= 10;
    }
    var i: i64 = tmp.len - 1;
    while i >= 0 {
        out.push(tmp[i]);
        i--;
    }
}

fn append_i64<B>(out: B&, v: i64) {
    if v < 0 {
        out.push('-');
        append_u64(out, 0 - (v as! u64));
    } else {
        append_u64(out, v as u64);
    }
}

fn append_hex64<B>(out: B&, v: u64) {
    var i: i64 = 15;
    while i >= 0 {
        let shift = i * 4;
        let nib = ((v >> shift) & 0xF) as u8;
        out.push(hex_nibble(nib));
        i--;
    }
}

fn append_json_escaped<B>(out: B&, s: const u8[:]) {
    for c in s {
        if c == '"' {
            out.append("\\\"");
        } else if c == '\\' {
            out.append("\\\\");
        } else if c == '\n' {
            out.append("\\n");
        } else if c == '\r' {
            out.append("\\r");
        } else if c == '\t' {
            out.append("\\t");
        } else if c == 8 {
            out.append("\\b");
        } else if c == 12 {
            out.append("\\f");
        } else if c < 32 {
            out.append("\\u00");
            out.push(hex_nibble(c >> 4));
            out.push(hex_nibble(c));
        } else {
            out.push(c);
        }
    }
}

fn glob_match(pat: const u8[:], text: const u8[:]) -> bool {
    var pi:       i64  = 0;
    var ti:       i64  = 0;
    var has_star: bool = false;
    var star_pi:  i64  = 0;
    var star_ti:  i64  = 0;
    let tlen = text.len;
    let plen = pat.len;

    while ti >= 0 && ti < tlen {
        if pi >= 0 && pi < plen && (pat[pi] == '?' || pat[pi] == text[ti]) {
            pi++;
            ti++;
        } else if pi >= 0 && pi < plen && pat[pi] == '*' {
            has_star = true;
            star_pi = pi + 1;
            star_ti = ti;
            pi++;
        } else if has_star {
            pi = star_pi;
            star_ti++;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while pi >= 0 && pi < plen && pat[pi] == '*' {
        pi++;
    }
    return pi == plen;
}

fn normalize_slashes<B>(s: const u8[:], out: B&) {
    for c in s {
        if c == '\\' {
            out.push('/');
        } else {
            out.push(c);
        }
    }
}
