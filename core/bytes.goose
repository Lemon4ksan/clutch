// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Byte slice wrappers delegating primitives to goose-core, plus clutch-specific line/glob/path helpers.
namespace clutch;

import std;
import goose_core from "github.com/Lemon4ksan/goose-core@v0.1.0";

inline fn is_ascii_space(c: u8) -> bool {
    return goose_core::is_ascii_space(c);
}

inline fn is_ascii_digit(c: u8) -> bool {
    return goose_core::is_ascii_digit(c);
}

fn is_all_ascii_digits(s: const u8[:]) -> bool {
    guard s.len > 0 else { return false; }
    for c in s {
        if !goose_core::is_ascii_digit(c) { return false; }
    }
    return true;
}

inline fn ascii_lower(c: u8) -> u8 {
    return goose_core::ascii_to_lower(c);
}

inline fn hex_nibble(n: u8) -> u8 {
    return goose_core::nibble_hex_lower(n);
}

inline fn set_bounded<B>(dst: B&, src: const u8[:]) -> bool {
    return goose_core::buf_set(dst, src);
}

inline fn slice_eq(a: const u8[:], b: const u8[:]) -> bool {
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

inline fn starts_with(s: const u8[:], p: const u8[:]) -> bool {
    return goose_core::starts_with(s, p);
}

inline fn ends_with(s: const u8[:], p: const u8[:]) -> bool {
    return goose_core::ends_with(s, p);
}

inline fn index_of_byte(s: const u8[:], b: u8) -> i64 {
    return goose_core::index_of_byte(s, b);
}

inline fn last_index_of_byte(s: const u8[:], b: u8) -> i64 {
    return goose_core::last_index_of_byte(s, b);
}

inline fn index_of(s: const u8[:], needle: const u8[:]) -> i64 {
    return goose_core::find(s, needle);
}

inline fn trim_ascii(s: const u8[:]) -> const u8[:] {
    return goose_core::trim_ascii_space(s);
}

// Splits `rem` at the first `delim`, preserving caller slice root provenance.
fn take_next_delim(rem: const u8[:], delim: u8) -> const u8[:], const u8[:] {
    let pos = goose_core::index_of_byte(rem, delim);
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
    return goose_core::parse_u64_dec(t);
}

fn parse_u64(s: const u8[:]) -> u64, bool {
    return goose_core::parse_u64_dec(goose_core::trim_ascii_space(s));
}

fn parse_i64(s: const u8[:]) -> i64, bool {
    return goose_core::parse_i64_dec(goose_core::trim_ascii_space(s));
}

inline fn append_u64<B>(out: B&, v: u64) {
    goose_core::format_u64_dec(v, out);
}

inline fn append_i64<B>(out: B&, v: i64) {
    goose_core::format_i64_dec(v, out);
}

inline fn append_hex64<B>(out: B&, v: u64) {
    goose_core::format_u64_hex_fixed(v, 16, out, false);
}

inline fn append_json_escaped<B>(out: B&, s: const u8[:]) {
    goose_core::escape_json_string(s, out);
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
