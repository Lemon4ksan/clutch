// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Zero-copy C lexical scanner and Goose C section/declaration parser.
namespace clutch;

import std;
import core.bytes;

struct Span {
    start: i64 = 0,
    end:   i64 = 0,
}

const DECL_TDECL:        i32 = 1;
const DECL_PDATA:        i32 = 2;
const DECL_GS_FILE:      i32 = 3;
const DECL_GS_LOC:       i32 = 4;
const DECL_SCALAR_CONST: i32 = 5;
const DECL_AGG_CONST:    i32 = 6;
const DECL_MUT_GLOBAL:   i32 = 7;
const DECL_GLOBALS_T:    i32 = 8;
const DECL_DL_PTR:       i32 = 9;
const DECL_DL_CALL:      i32 = 10;
const DECL_DL_TABLE:     i32 = 11;
const DECL_EXT_PROTO:    i32 = 12;
const DECL_PROTO:        i32 = 13;
const DECL_FN:           i32 = 14;
const DECL_ENTRY_FN:     i32 = 15;
const DECL_THUNK_FN:     i32 = 16;

const FLAG_STATIC:      i32 = 1;
const FLAG_GS_INLINE:   i32 = 2;
const FLAG_GS_NOINLINE: i32 = 4;
const FLAG_TLS:         i32 = 8;
const FLAG_DLLEXPORT:   i32 = 16;
const FLAG_SIMD:        i32 = 32;

struct DeclItem {
    span:     Span = Span { .. },
    name:     Span = Span { .. },
    kind:     i32  = 0,
    flags:    i32  = 0,
    line_dir: Span = Span { .. },
}

root struct ParsedC {
    preamble:         Span          = Span { .. },
    rt_impl:          Span          = Span { .. },
    rt_threads:       Span          = Span { .. },
    rt_os:            Span          = Span { .. },
    runtime_ext:      Span          = Span { .. },
    includes:         Span          = Span { .. },
    gs_globals_block: Span          = Span { .. },
    is_standalone:    bool          = false,
    has_gs_debug:     bool          = false,
    uses_threads:     bool          = false,
    tdecls:           DeclItem[>..] = [],
    pdata:            DeclItem[>..] = [],
    data_items:       DeclItem[>..] = [],
    ext_items:        DeclItem[>..] = [],
    protos:           DeclItem[>..] = [],
    fns:              DeclItem[>..] = [],
}

// Returns the byte slice of `src` covered by `sp`, preserving caller slice provenance.
checkfree inline fn span_slice(src: const u8[:], sp: Span) -> const u8[:] {
    let b = sp.start;
    let e = sp.end;
    guard b >= 0 && e >= b && e <= src.len else {
        return src[src.len..];
    }
    return src[b..e];
}

checkfree inline fn is_horiz_space(c: u8) -> bool {
    return c == ' ' || c == '\t';
}

checkfree inline fn is_c_ident_start(c: u8) -> bool {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_';
}

checkfree inline fn is_c_ident_cont(c: u8) -> bool {
    return is_c_ident_start(c) || is_ascii_digit(c);
}

// True when `id_start` is immediately preceded (ignoring ASCII whitespace)
// by C member-access operator `.` (excluding `...`) or `->`.
fn is_member_access_ident(src: const u8[:], start_lim: i64, id_start: i64) -> bool {
    let lo = max(0, start_lim);
    let end = min(id_start, src.len);
    var p = end - 1;
    while p >= lo && p < end && is_ascii_space(src[p]) {
        p--;
    }
    guard p >= lo && p < end else { return false; }
    if src[p] == '.' {
        if p >= lo + 2 && src[p - 1] == '.' && src[p - 2] == '.' {
            return false;
        }
        return true;
    }
    if src[p] == '>' && p > lo && src[p - 1] == '-' {
        return true;
    }
    return false;
}

// True if `pos` is preceded on its line only by horizontal whitespace.
fn at_line_start(src: const u8[:], pos: i64) -> bool {
    var i = pos - 1;
    let n = src.len;
    if i >= n { return true; }
    while i >= 0 {
        if i >= src.len { break; }
        let c = src[i];
        if c == '\n' { return true; }
        if !is_horiz_space(c) { return false; }
        i--;
    }
    return true;
}

fn skip_c_quoted(src: const u8[:], pos: i64, limit: i64, quote: u8) -> i64 {
    let lim = min(limit, src.len);
    var i = pos + 1;
    while i >= 0 && i < lim {
        let c = src[i];
        if c == '\\' {
            i += 2;
            continue;
        }
        if c == quote { return i + 1; }
        i++;
    }
    return lim;
}

fn skip_c_block_comment(src: const u8[:], pos: i64, limit: i64) -> i64 {
    let lim = min(limit, src.len);
    var i = pos + 2;
    while i >= 0 && i < lim {
        let next = i + 1;
        if next < 0 || next >= lim { break; }
        if src[i] == '*' && src[next] == '/' { return i + 2; }
        i++;
    }
    return lim;
}

// Stops at the terminating `\n` (or `limit`), respecting `\` line continuations.
fn skip_c_line_comment(src: const u8[:], pos: i64, limit: i64) -> i64 {
    let lim = min(limit, src.len);
    var i = pos + 2;
    var last_non_cr: u8 = 0;
    while i >= 0 && i < lim {
        let c = src[i];
        if c == '\n' {
            if last_non_cr == '\\' {
                last_non_cr = 0;
                i++;
                continue;
            }
            return i;
        }
        if c != '\r' { last_non_cr = c; }
        i++;
    }
    return lim;
}

// Scans a preprocessor directive starting at `#` (`pos`), returning `(line_end, next_pos)`.
fn skip_pp_line(src: const u8[:], pos: i64, limit: i64) -> i64, i64 {
    let lim = min(limit, src.len);
    var i = pos;
    var last_non_cr: u8 = 0;
    while i >= 0 && i < lim {
        let c = src[i];
        let next = i + 1;
        if c == '/' && next >= 0 && next < lim && src[next] == '*' {
            i = skip_c_block_comment(src, i, lim);
            last_non_cr = ' ';
            continue;
        }
        if c == '/' && next >= 0 && next < lim && src[next] == '/' {
            i = skip_c_line_comment(src, i, lim);
            continue;
        }
        if c == '\n' {
            if last_non_cr == '\\' {
                last_non_cr = 0;
                i++;
                continue;
            }
            var le = i;
            while le > pos && le > 0 && le <= lim && (src[le - 1] == '\r' || is_horiz_space(src[le - 1])) {
                le--;
            }
            return le, i + 1;
        }
        if c != '\r' { last_non_cr = c; }
        i++;
    }
    var le = lim;
    while le > pos && le > 0 && le <= lim && (src[le - 1] == '\r' || is_horiz_space(src[le - 1])) {
        le--;
    }
    return le, lim;
}

// Skips C preprocessing numbers (`1ull`, `0xdeadbeef`, `3.14e-2f`) so suffixes never emit as idents.
fn skip_pp_number(src: const u8[:], pos: i64, limit: i64) -> i64 {
    let lim = min(limit, src.len);
    var i = pos;
    if i >= 0 && i < lim && src[i] == '.' { i++; }
    while i >= 0 && i < lim {
        let c = src[i];
        let next = i + 1;
        if (c == 'e' || c == 'E' || c == 'p' || c == 'P') && next >= 0 && next < lim &&
           (src[next] == '+' || src[next] == '-') {
            i += 2;
            continue;
        }
        if is_c_ident_cont(c) || c == '.' {
            i++;
            continue;
        }
        break;
    }
    return i;
}

fn read_pp_directive_kw(src: const u8[:], hash_pos: i64, line_end: i64) -> Span {
    let lim = min(line_end, src.len);
    var i = hash_pos + 1;
    while i >= 0 && i < lim && is_horiz_space(src[i]) {
        i++;
    }
    guard i >= 0 && i < lim && is_c_ident_start(src[i]) else {
        return Span { start: hash_pos, end: hash_pos };
    }
    let start = i;
    while i >= 0 && i < lim && is_c_ident_cont(src[i]) {
        i++;
    }
    return Span { start: start, end: i };
}

// If `pos` starts a quoted literal, comment, or (when `skip_pp`) `#...` directive, returns the index past it; else `pos`.
fn step_c_noncode(
    src:     const u8[:],
    pos:     i64,
    limit:   i64,
    skip_pp: bool,
) -> i64 {
    let lim = min(limit, src.len);
    guard pos >= 0 && pos < lim else { return pos; }
    let c = src[pos];
    if c == '"' || c == '\'' {
        return skip_c_quoted(src, pos, lim, c);
    }
    let next = pos + 1;
    if c == '/' && next >= 0 && next < lim {
        if src[next] == '*' { return skip_c_block_comment(src, pos, lim); }
        if src[next] == '/' { return skip_c_line_comment(src, pos, lim); }
    }
    if skip_pp && c == '#' && at_line_start(src, pos) {
        let _, next_p = skip_pp_line(src, pos, lim);
        return next_p;
    }
    return pos;
}

// Skips whitespace, comments, and (optionally) preprocessor directives starting at `#`.
fn skip_trivia(
    src:     const u8[:],
    pos:     i64,
    limit:   i64,
    skip_pp: bool,
) -> i64 {
    let lim = min(limit, src.len);
    var i = pos;
    while i >= 0 && i < lim {
        let c = src[i];
        if is_ascii_space(c) {
            i++;
            continue;
        }
        let np = step_c_noncode(src, i, lim, skip_pp);
        if np != i && c != '"' && c != '\'' {
            i = np;
            continue;
        }
        break;
    }
    return i;
}

// Scans from `pos` up to `limit`, skipping literals, comments, and `#line`, returning the next C identifier.
fn next_c_ident(src: const u8[:], pos: i64&, limit: i64) -> Span {
    var lim = limit;
    if lim > src.len { lim = src.len; }
    if lim < 0 { lim = 0; }
    if pos < 0 { pos = 0; }
    if pos >= lim {
        pos = lim;
        return Span { start: lim, end: lim };
    }

    var i = pos;
    while i >= 0 && i < lim {
        let c = src[i];
        if is_ascii_space(c) {
            i++;
        } else if c == '#' && at_line_start(src, i) {
            let le, next_p = skip_pp_line(src, i, lim);
            let kw = read_pp_directive_kw(src, i, le);
            if span_slice(src, kw) == "line" {
                i = next_p;
            } else {
                i++;
            }
        } else {
            let np = step_c_noncode(src, i, lim, false);
            if np != i {
                i = np;
            } else if is_ascii_digit(c) || (c == '.' && i + 1 < lim && is_ascii_digit(src[i + 1])) {
                i = skip_pp_number(src, i, lim);
            } else if is_c_ident_start(c) {
                let start = i;
                i++;
                while i >= 0 && i < lim && is_c_ident_cont(src[i]) {
                    i++;
                }
                pos = i;
                return Span { start: start, end: i };
            } else {
                i++;
            }
        }
    }

    pos = lim;
    return Span { start: lim, end: lim };
}

// True if `head` begins with Goose's generated-C header comment.
fn is_goose_c(head: const u8[:]) -> bool {
    var i: i64 = 0;
    for k in head.len {
        if !is_ascii_space(head[k]) { break; }
        i = k + 1;
    }
    return starts_with(head[i..], "/* Generated by the Goose compiler from ");
}

fn advance_past_newline(src: const u8[:], pos: i64, limit: i64) -> i64 {
    let lim = min(limit, src.len);
    var i = pos;
    while i >= 0 && i < lim && src[i] != '\n' {
        i++;
    }
    if i < lim { i++; }
    return i;
}

// Finds an exact line-anchored section marker (`/* ---- ... ---- */`), returning `(line_start, after_line)`.
fn find_line_marker(
    src:    const u8[:],
    start:  i64,
    limit:  i64,
    marker: const u8[:],
) -> i64, i64 {
    guard start >= 0 && limit <= src.len && start <= limit && marker.len > 0 else {
        return -1, -1;
    }
    var i = start;
    if i > 0 && src[i - 1] != '\n' {
        i = advance_past_newline(src, i, limit);
    }
    while i >= 0 && i <= limit - marker.len {
        let end_i = i + marker.len;
        if end_i < i || end_i > limit { break; }
        if src[i] == marker[0] && src[i..end_i] == marker {
            var after = end_i;
            while after >= 0 && after < limit && is_horiz_space(src[after]) {
                after++;
            }
            if after == limit { return i, limit; }
            if after >= 0 && after < limit {
                let next = after + 1;
                if src[after] == '\r' && next >= 0 && next < limit && src[next] == '\n' {
                    return i, after + 2;
                }
                if src[after] == '\n' { return i, after + 1; }
            }
        }
        i = advance_past_newline(src, i, limit);
    }
    return -1, -1;
}

// Finds the first line in `[start .. limit)` starting with `prefix` at column 0.
fn find_line_prefix(
    src:    const u8[:],
    start:  i64,
    limit:  i64,
    prefix: const u8[:],
) -> i64 {
    guard start >= 0 && limit <= src.len && start <= limit && prefix.len > 0 else {
        return -1;
    }
    var i = start;
    if i > 0 && src[i - 1] != '\n' {
        i = advance_past_newline(src, i, limit);
    }
    while i >= 0 && i <= limit - prefix.len {
        let end_i = i + prefix.len;
        if end_i < i || end_i > limit { break; }
        if src[i] == prefix[0] && src[i..end_i] == prefix {
            return i;
        }
        i = advance_past_newline(src, i, limit);
    }
    return -1;
}

fn find_banner_pos(
    src:   const u8[:],
    start: i64,
    limit: i64,
    p1:    const u8[:],
    p2:    const u8[:],
    p3:    const u8[:],
) -> i64 {
    let a = find_line_prefix(src, start, limit, p1);
    if a >= 0 { return a; }
    if p2.len > 0 {
        let b = find_line_prefix(src, start, limit, p2);
        if b >= 0 { return b; }
    }
    if p3.len > 0 {
        return find_line_prefix(src, start, limit, p3);
    }
    return -1;
}

// Extracts the non-comment value token on a `#define NAME [VAL]` line; returns true if defined and non-"0".
fn define_is_nonzero(src: const u8[:], val_start: i64, line_end: i64) -> bool {
    let lim = min(line_end, src.len);
    let i = skip_trivia(src, val_start, lim, false);
    if i < 0 || i >= lim { return true; }
    var val_end = i;
    while val_end >= i && val_end < lim {
        let c = src[val_end];
        if is_ascii_space(c) { break; }
        let next = val_end + 1;
        if c == '/' && next >= 0 && next < lim && (src[next] == '*' || src[next] == '/') {
            break;
        }
        val_end++;
    }
    return src[i..val_end] != "0";
}

fn scan_preamble_flags(
    src:   const u8[:],
    start: i64,
    end:   i64,
    out:   ParsedC&,
) -> bool {
    let lim = min(end, src.len);
    var has_separate = false;
    var i = start;
    while i >= 0 && i < lim {
        if src[i] == '#' && at_line_start(src, i) {
            let le, next_p = skip_pp_line(src, i, lim);
            let kw = read_pp_directive_kw(src, i, le);
            if span_slice(src, kw) == "define" {
                var p = kw.end;
                let macro_sp = next_c_ident(src, p, le);
                let mname = span_slice(src, macro_sp);
                if mname == "GS_SEPARATE_RUNTIME" {
                    if define_is_nonzero(src, p, le) { has_separate = true; }
                } else if mname == "GS_DEBUG" {
                    if define_is_nonzero(src, p, le) { out.has_gs_debug = true; }
                } else if mname == "GS_NEED_THREADS" {
                    if define_is_nonzero(src, p, le) { out.uses_threads = true; }
                }
            }
            i = next_p;
            continue;
        }
        i = advance_past_newline(src, i, lim);
    }
    return has_separate;
}

// Scans from `pos` until `;` (or `{` before `=` when `stop_on_fn_brace`) at depth 0, returning `(term_pos, eq_pos, is_brace, has_init_brace)`.
fn scan_decl_end(
    src:              const u8[:],
    pos:              i64,
    limit:            i64,
    stop_on_fn_brace: bool,
) -> i64, i64, bool, bool {
    let lim = min(limit, src.len);
    var i = pos;
    var brace_d: i64 = 0;
    var paren_d: i64 = 0;
    var brack_d: i64 = 0;
    var eq_pos:  i64 = -1;
    var has_init_brace = false;

    while i >= 0 && i < lim {
        let np = step_c_noncode(src, i, lim, true);
        if np != i {
            i = np;
            continue;
        }
        let c = src[i];
        if c == '{' {
            if stop_on_fn_brace && eq_pos < 0 && brace_d == 0 && paren_d == 0 && brack_d == 0 {
                return i, eq_pos, true, false;
            }
            if eq_pos >= 0 { has_init_brace = true; }
            brace_d++;
        } else if c == '}' {
            if brace_d > 0 { brace_d--; }
        } else if c == '(' {
            paren_d++;
        } else if c == ')' {
            if paren_d > 0 { paren_d--; }
        } else if c == '[' {
            brack_d++;
        } else if c == ']' {
            if brack_d > 0 { brack_d--; }
        } else if c == '=' && brace_d == 0 && paren_d == 0 && brack_d == 0 && eq_pos < 0 {
            eq_pos = i;
        } else if c == ';' && brace_d == 0 && paren_d == 0 && brack_d == 0 {
            return i, eq_pos, false, has_init_brace;
        }
        i++;
    }
    return -1, eq_pos, false, has_init_brace;
}

// Skips balanced `(...)`, `[...]`, or `{...}` starting at `pos` (`src[pos] == open_ch`).
fn skip_balanced(
    src:      const u8[:],
    pos:      i64,
    limit:    i64,
    open_ch:  u8,
    close_ch: u8,
) -> i64 {
    let lim = min(limit, src.len);
    var i = pos + 1;
    var depth: i64 = 1;
    while i >= 0 && i < lim {
        let np = step_c_noncode(src, i, lim, true);
        if np != i {
            i = np;
            continue;
        }
        let c = src[i];
        if c == open_ch {
            depth++;
        } else if c == close_ch {
            depth--;
            if depth == 0 { return i + 1; }
        }
        i++;
    }
    return lim;
}

// Returns the last top-level identifier in `[start .. end)`, skipping nested `{}`, `()`, `[]` and optional `GS_ALIGN1`.
fn last_top_ident(
    src:          const u8[:],
    start:        i64,
    end:          i64,
    ignore_align: bool,
) -> Span {
    let lim = min(end, src.len);
    var last = Span { start: start, end: start };
    var i = start;
    while i >= 0 && i < lim {
        let np = step_c_noncode(src, i, lim, true);
        if np != i {
            i = np;
            continue;
        }
        let c = src[i];
        if is_ascii_space(c) {
            i++;
        } else if c == '{' {
            i = skip_balanced(src, i, lim, '{', '}');
        } else if c == '(' {
            i = skip_balanced(src, i, lim, '(', ')');
        } else if c == '[' {
            i = skip_balanced(src, i, lim, '[', ']');
        } else if is_ascii_digit(c) {
            i = skip_pp_number(src, i, lim);
        } else if is_c_ident_start(c) {
            let id_start = i;
            i++;
            while i >= 0 && i < lim && is_c_ident_cont(src[i]) {
                i++;
            }
            let cand = Span { start: id_start, end: i };
            if !(ignore_align && span_slice(src, cand) == "GS_ALIGN1") {
                last = cand;
            }
        } else {
            i++;
        }
    }
    return last;
}

fn extract_tdecl_name(src: const u8[:], decl_start: i64, decl_end: i64) -> Span {
    let lim = min(decl_end, src.len);
    var p = decl_start;
    let kw = next_c_ident(src, p, lim);
    let kws = span_slice(src, kw);
    if kws == "typedef" {
        return last_top_ident(src, decl_start, lim, true);
    }
    if kws == "struct" || kws == "union" || kws == "enum" {
        p = skip_trivia(src, p, lim, true);
        if p >= 0 && p < lim && is_c_ident_start(src[p]) {
            return next_c_ident(src, p, lim);
        }
    }
    return Span { start: decl_start, end: decl_start };
}

// Extracts the function name and parameter-list `(` position from a signature header `[start .. end)`.
fn extract_fn_name_and_paren(src: const u8[:], start: i64, end: i64) -> Span, i64 {
    let lim = min(end, src.len);
    var last_id = Span { start: start, end: start };
    var cand_name = Span { start: start, end: start };
    var cand_paren: i64 = lim;
    var i = start;

    while i >= 0 && i < lim {
        let np = step_c_noncode(src, i, lim, true);
        if np != i {
            i = np;
            continue;
        }
        let c = src[i];
        if is_ascii_space(c) {
            i++;
        } else if c == '(' {
            let ls = span_slice(src, last_id);
            if last_id.end > last_id.start && ls != "__declspec" && ls != "__attribute__" &&
               ls != "__attribute" {
                cand_name = last_id;
                cand_paren = i;
            }
            i = skip_balanced(src, i, lim, '(', ')');
        } else if is_ascii_digit(c) {
            i = skip_pp_number(src, i, lim);
        } else if is_c_ident_start(c) {
            let s = i;
            i++;
            while i >= 0 && i < lim && is_c_ident_cont(src[i]) {
                i++;
            }
            last_id = Span { start: s, end: i };
        } else {
            i++;
        }
    }
    return cand_name, cand_paren;
}

// Extracts `foo` from a top-level `(*foo)` declarator in `static <ret> (*foo)(<params>);`.
fn extract_fn_ptr_name(src: const u8[:], start: i64, end: i64) -> Span {
    let lim = min(end, src.len);
    var i = start;
    while i >= 0 && i < lim {
        let np = step_c_noncode(src, i, lim, true);
        if np != i {
            i = np;
            continue;
        }
        if src[i] == '(' {
            var p = skip_trivia(src, i + 1, lim, true);
            if p >= 0 && p < lim && src[p] == '*' {
                p = skip_trivia(src, p + 1, lim, true);
                if p >= 0 && p < lim && is_c_ident_start(src[p]) {
                    let id = next_c_ident(src, p, lim);
                    let after = skip_trivia(src, p, lim, true);
                    if after >= 0 && after < lim && src[after] == ')' {
                        return id;
                    }
                }
            }
            i = skip_balanced(src, i, lim, '(', ')');
            continue;
        }
        i++;
    }
    return Span { start: start, end: start };
}

fn scan_header_flags(src: const u8[:], start: i64, end: i64) -> i32 {
    var flags: i32 = 0;
    var p = start;
    while p < end {
        let id = next_c_ident(src, p, end);
        if id.end <= id.start { break; }
        let s = span_slice(src, id);
        if s == "static" { flags |= FLAG_STATIC; }
        else if s == "GS_INLINE" { flags |= FLAG_GS_INLINE; }
        else if s == "GS_NOINLINE" { flags |= FLAG_GS_NOINLINE; }
        else if s == "GS_TLS" { flags |= FLAG_TLS; }
        else if s == "dllexport" { flags |= FLAG_DLLEXPORT; }
    }
    return flags;
}

fn has_ident(src: const u8[:], start: i64, end: i64, target: const u8[:]) -> bool {
    var p = start;
    while p < end {
        let id = next_c_ident(src, p, end);
        if id.end <= id.start { break; }
        if span_slice(src, id) == target { return true; }
    }
    return false;
}

fn push_decl(dst: DeclItem[>..]&, start: i64, end: i64, name: Span, kind: i32, flags: i32) {
    dst.push(DeclItem { span: Span { start: start, end: end }, name: name, kind: kind, flags: flags, .. });
}

fn parse_types_section(src: const u8[:], start: i64, end: i64, out: ParsedC&) {
    var pos = start;
    while pos >= 0 && pos < end {
        pos = skip_trivia(src, pos, end, true);
        if pos >= end { break; }

        let decl_start = pos;
        let semi, eq_pos, _, _ = scan_decl_end(src, decl_start, end, false);
        if semi < 0 { break; }
        let decl_end = semi + 1;

        var p = decl_start;
        let first_id = next_c_ident(src, p, decl_end);
        if span_slice(src, first_id) == "static" {
            let head_end = if eq_pos >= 0 { eq_pos } else { decl_end };
            push_decl(out.pdata, decl_start, decl_end, last_top_ident(src, decl_start, head_end, false), DECL_PDATA, FLAG_STATIC);
        } else {
            push_decl(out.tdecls, decl_start, decl_end, extract_tdecl_name(src, decl_start, decl_end), DECL_TDECL, 0);
        }
        pos = decl_end;
    }
}

fn extend_globals_block(out: ParsedC&, start: i64, end: i64) {
    if out.gs_globals_block.end <= out.gs_globals_block.start {
        out.gs_globals_block = Span { start: start, end: end };
    } else {
        out.gs_globals_block.end = end;
    }
}

fn parse_data_section(src: const u8[:], start: i64, end: i64, out: ParsedC&) {
    let lim = min(end, src.len);
    var pos = start;
    while pos >= 0 && pos < lim {
        pos = skip_trivia(src, pos, lim, false);
        if pos < 0 || pos >= lim { break; }

        if src[pos] == '#' && at_line_start(src, pos) {
            let le, next_p = skip_pp_line(src, pos, lim);
            let kw = read_pp_directive_kw(src, pos, le);
            if span_slice(src, kw) == "define" {
                var p = kw.end;
                let macro_sp = next_c_ident(src, p, le);
                if span_slice(src, macro_sp) == "GS_GL" {
                    extend_globals_block(out, pos, le);
                    if has_ident(src, p, le, "gs_gl") {
                        out.uses_threads = true;
                    }
                }
            }
            pos = next_p;
            continue;
        }

        let decl_start = pos;
        let semi, eq_pos, _, has_init_brace = scan_decl_end(src, decl_start, end, false);
        if semi < 0 { break; }
        let decl_end = semi + 1;
        let head_end = if eq_pos >= 0 { eq_pos } else { decl_end };

        let name_sp = last_top_ident(src, decl_start, head_end, false);
        let name_s = span_slice(src, name_sp);
        let flags = scan_header_flags(src, decl_start, head_end);

        var p = decl_start;
        let first_id = next_c_ident(src, p, head_end);
        let is_typedef = span_slice(src, first_id) == "typedef";
        let has_const = has_ident(src, decl_start, head_end, "const");

        var kind = DECL_MUT_GLOBAL;
        if is_typedef {
            kind = DECL_GLOBALS_T;
            if name_s == "gs_globals_t" {
                extend_globals_block(out, decl_start, decl_end);
            }
        } else if starts_with(name_s, "gs_file") && name_s.len > 7 && is_all_ascii_digits(name_s[7..]) {
            kind = DECL_GS_FILE;
        } else if starts_with(name_s, "gs_loc") && name_s.len > 6 && is_all_ascii_digits(name_s[6..]) {
            kind = DECL_GS_LOC;
        } else if has_const && eq_pos >= 0 {
            kind = if has_init_brace { DECL_AGG_CONST } else { DECL_SCALAR_CONST };
        } else if name_s == "gs_globals_main" {
            extend_globals_block(out, decl_start, decl_end);
        }

        push_decl(out.data_items, decl_start, decl_end, name_sp, kind, flags);
        pos = decl_end;
    }
}

fn parse_ext_section(src: const u8[:], start: i64, end: i64, out: ParsedC&) {
    var pos = start;
    while pos >= 0 && pos < end {
        pos = skip_trivia(src, pos, end, true);
        if pos >= end { break; }

        let decl_start = pos;
        let term_pos, eq_pos, is_brace, _ = scan_decl_end(src, decl_start, end, true);
        if term_pos < 0 { break; }

        if is_brace {
            let decl_end = skip_balanced(src, term_pos, end, '{', '}');
            let name_sp, paren_pos = extract_fn_name_and_paren(src, decl_start, term_pos);
            push_decl(out.ext_items, decl_start, decl_end, name_sp, DECL_DL_CALL, scan_header_flags(src, decl_start, paren_pos));
            pos = decl_end;
            continue;
        }

        let decl_end = term_pos + 1;
        if eq_pos >= 0 {
            push_decl(out.ext_items, decl_start, decl_end, last_top_ident(src, decl_start, eq_pos, false), DECL_DL_TABLE, scan_header_flags(src, decl_start, eq_pos));
        } else {
            let ptr_name = extract_fn_ptr_name(src, decl_start, decl_end);
            if ptr_name.end > ptr_name.start {
                let flags = scan_header_flags(src, decl_start, ptr_name.start);
                if (flags & FLAG_STATIC) != 0 && starts_with(span_slice(src, ptr_name), "gs_dl") {
                    push_decl(out.ext_items, decl_start, decl_end, ptr_name, DECL_DL_PTR, flags);
                    pos = decl_end;
                    continue;
                }
            }
            let name_sp, paren_pos = extract_fn_name_and_paren(src, decl_start, decl_end);
            push_decl(out.ext_items, decl_start, decl_end, name_sp, DECL_EXT_PROTO, scan_header_flags(src, decl_start, paren_pos));
        }
        pos = decl_end;
    }
}

fn parse_protos_section(src: const u8[:], start: i64, end: i64, out: ParsedC&) {
    var pos = start;
    while pos >= 0 && pos < end {
        pos = skip_trivia(src, pos, end, true);
        if pos >= end { break; }

        let decl_start = pos;
        let semi, _, _, _ = scan_decl_end(src, decl_start, end, false);
        if semi < 0 { break; }
        let decl_end = semi + 1;

        let name_sp, paren_pos = extract_fn_name_and_paren(src, decl_start, decl_end);
        push_decl(out.protos, decl_start, decl_end, name_sp, DECL_PROTO, scan_header_flags(src, decl_start, paren_pos));
        pos = decl_end;
    }
}

fn classify_code_fn(src: const u8[:], name_sp: Span, flags: i32) -> i32 {
    let name = span_slice(src, name_sp);
    if starts_with(name, "gs_tmain_") {
        return DECL_THUNK_FN;
    }
    if (flags & FLAG_DLLEXPORT) != 0 || (flags & FLAG_STATIC) == 0 {
        return DECL_ENTRY_FN;
    }
    if name == "main" || name == "gs_program_init" || name == "gs_init_globals" ||
       name == "goose_init" || name == "goose_exit" || name == "gs_export_refused" ||
       name == "gs_jit_cleanup" {
        return DECL_ENTRY_FN;
    }
    return DECL_FN;
}

// Scans a function body starting at `{`, updating `active_line` on any `#line` inside.
fn scan_fn_body(
    src:         const u8[:],
    open_brace:  i64,
    limit:       i64,
    active_line: Span&,
) -> i64 {
    let lim = min(limit, src.len);
    var i = open_brace + 1;
    var depth: i64 = 1;
    while i >= 0 && i < lim {
        let c = src[i];
        if c == '#' && at_line_start(src, i) {
            let le, next_p = skip_pp_line(src, i, lim);
            if span_slice(src, read_pp_directive_kw(src, i, le)) == "line" {
                active_line = Span { start: i, end: le };
            }
            i = next_p;
            continue;
        }
        let np = step_c_noncode(src, i, lim, false);
        if np != i {
            i = np;
            continue;
        }
        if c == '{' {
            depth++;
        } else if c == '}' {
            depth--;
            if depth == 0 { return i + 1; }
        }
        i++;
    }
    return lim;
}

// Scans from after an opening `#if*` line to its matching `#endif`, returning `(endif_line_start, endif_line_end, next_pos)`.
fn scan_to_matching_endif(
    src:         const u8[:],
    pos:         i64,
    limit:       i64,
    active_line: Span&,
) -> i64, i64, i64 {
    let lim = min(limit, src.len);
    var i = pos;
    var pp_depth: i64 = 1;
    while i >= 0 && i < lim {
        if src[i] == '#' && at_line_start(src, i) {
            let le, next_p = skip_pp_line(src, i, lim);
            let kws = span_slice(src, read_pp_directive_kw(src, i, le));
            if kws == "if" || kws == "ifdef" || kws == "ifndef" {
                pp_depth++;
            } else if kws == "endif" {
                pp_depth--;
                if pp_depth == 0 { return i, le, next_p; }
            } else if kws == "line" {
                active_line = Span { start: i, end: le };
            }
            i = next_p;
            continue;
        }
        let np = step_c_noncode(src, i, lim, false);
        if np != i {
            i = np;
            continue;
        }
        i++;
    }
    return lim, lim, lim;
}

// Parses a single function header+body in `[pos .. limit)`, returning `(header_start, open_brace, fn_end, name, flags)`.
fn parse_one_fn(
    src:         const u8[:],
    pos:         i64,
    limit:       i64,
    active_line: Span&,
) -> i64, i64, i64, Span, i32 {
    let lim = min(limit, src.len);
    var i = pos;
    var paren_d: i64 = 0;
    while i >= 0 && i < lim {
        let c = src[i];
        if c == '#' && at_line_start(src, i) {
            let le, next_p = skip_pp_line(src, i, lim);
            if span_slice(src, read_pp_directive_kw(src, i, le)) == "line" {
                active_line = Span { start: i, end: le };
            }
            i = next_p;
            continue;
        }
        let np = step_c_noncode(src, i, lim, false);
        if np != i {
            i = np;
            continue;
        }
        if c == '(' {
            paren_d++;
        } else if c == ')' {
            if paren_d > 0 { paren_d--; }
        } else if c == '{' && paren_d == 0 {
            let name_sp, paren_pos = extract_fn_name_and_paren(src, pos, i);
            let flags = scan_header_flags(src, pos, paren_pos);
            let fn_end = scan_fn_body(src, i, lim, active_line);
            return pos, i, fn_end, name_sp, flags;
        } else if c == ';' && paren_d == 0 {
            return pos, -1, i + 1, Span { .. }, 0;
        }
        i++;
    }
    return pos, -1, lim, Span { .. }, 0;
}

// Inspects functions inside `[inner_start .. inner_end)`, returning `(count, last_name, last_flags)`.
fn inspect_fns_in_block(
    src:         const u8[:],
    inner_start: i64,
    inner_end:   i64,
) -> i64, Span, i32 {
    var count: i64 = 0;
    var last_name = Span { .. };
    var last_flags: i32 = 0;
    var dummy_line = Span { .. };
    var p = inner_start;

    while p >= 0 && p < inner_end {
        p = skip_trivia(src, p, inner_end, true);
        if p >= inner_end { break; }
        let _, open_b, next_p, name_sp, flags = parse_one_fn(src, p, inner_end, dummy_line);
        if open_b >= 0 && name_sp.end > name_sp.start {
            count++;
            last_name = name_sp;
            last_flags = flags;
        }
        if next_p <= p { break; }
        p = next_p;
    }
    return count, last_name, last_flags;
}

// Extracts the base function stem from `<base>_simd<N>[_<M>]` or `<base>_v<N>`, or empty if none.
fn simd_variant_stem(name: const u8[:]) -> const u8[:] {
    let nlen = name.len;
    var search_from: i64 = 1;
    while search_from >= 0 && search_from < nlen {
        if search_from >= name.len { break; }
        let rel = index_of(name[search_from..], "_simd");
        if rel < 0 { break; }
        let simd_pos = search_from + rel;
        let tail_start = simd_pos + 5;
        if simd_pos < 0 || simd_pos > name.len || tail_start < 0 || tail_start > name.len { break; }
        let tail = name[tail_start..];
        var d_end: i64 = 0;
        for k in tail.len {
            if !is_ascii_digit(tail[k]) { break; }
            d_end = k + 1;
        }
        if d_end > 0 {
            if d_end == tail.len { return name[..simd_pos]; }
            let after_us = d_end + 1;
            if d_end < tail.len && tail[d_end] == '_' && after_us > 0 && after_us <= tail.len &&
               is_all_ascii_digits(tail[after_us..]) {
                return name[..simd_pos];
            }
        }
        search_from = simd_pos + 1;
    }
    let v_pos = last_index_of_byte(name, 'v');
    let v_prev = v_pos - 1;
    let v_next = v_pos + 1;
    if v_pos > 1 && v_prev >= 0 && v_prev < name.len && v_next > 0 && v_next <= name.len &&
       name[v_prev] == '_' && is_all_ascii_digits(name[v_next..]) {
        return name[..v_prev];
    }
    return name[name.len..];
}

fn is_simd_dispatcher(
    src:        const u8[:],
    variant_sp: Span,
    disp_sp:    Span,
    body_start: i64,
    body_end:   i64,
) -> bool {
    let vname = span_slice(src, variant_sp);
    let stem = simd_variant_stem(vname);
    guard stem.len > 0 else { return false; }
    if stem == span_slice(src, disp_sp) {
        return true;
    }
    return has_ident(src, body_start, body_end, "gs_simd_level") &&
           has_ident(src, body_start, body_end, vname);
}

fn push_code_fn(src: const u8[:], start: i64, end: i64, name: Span, flags: i32, line: Span, out: ParsedC&) {
    out.fns.push(DeclItem {
        span:     Span { start: start, end: end },
        name:     name,
        kind:     classify_code_fn(src, name, flags),
        flags:    flags,
        line_dir: line,
    });
}

fn flush_pending_simd(
    src:     const u8[:],
    start:   i64&,
    end:     i64,
    variant: Span&,
    flags:   i32&,
    line:    Span,
    out:     ParsedC&,
) {
    if start >= 0 && variant.end > variant.start {
        push_code_fn(src, start, end, variant, flags | FLAG_SIMD, line, out);
    }
    start = -1;
    variant = Span { .. };
    flags = 0;
}

fn is_simd_guard_line(src: const u8[:], start: i64, end: i64) -> bool {
    return has_ident(src, start, end, "GS_SIMD") || has_ident(src, start, end, "GS_SIMD_VERSION");
}

fn parse_code_section(src: const u8[:], start: i64, end: i64, out: ParsedC&) {
    let lim = min(end, src.len);
    var active_line = Span { .. };
    var pending_simd_start: i64 = -1;
    var pending_simd_end:   i64 = -1;
    var pending_simd_line = Span { .. };
    var pending_simd_variant = Span { .. };
    var pending_simd_flags: i32 = 0;

    var pending_exp_start: i64 = -1;
    var pending_exp_line = Span { .. };
    var pending_exp_dllexport = false;

    var pos = start;
    while pos >= 0 && pos < lim {
        pos = skip_trivia(src, pos, lim, false);
        if pos < 0 || pos >= lim { break; }

        if src[pos] == '#' && at_line_start(src, pos) {
            let le, next_p = skip_pp_line(src, pos, lim);
            let kw = read_pp_directive_kw(src, pos, le);
            let kws = span_slice(src, kw);

            if kws == "line" {
                active_line = Span { start: pos, end: le };
                pos = next_p;
                continue;
            }

            if kws == "if" || kws == "ifdef" || kws == "ifndef" {
                let unit_line = active_line;
                var inner_line = active_line;
                let endif_start, endif_end, after_endif = scan_to_matching_endif(
                    src, next_p, end, inner_line,
                );

                if is_simd_guard_line(src, kw.end, le) {
                    let cnt, vname, vflags = inspect_fns_in_block(src, next_p, endif_start);
                    let vstem = if cnt > 0 {
                        simd_variant_stem(span_slice(src, vname))
                    } else {
                        src[src.len..]
                    };
                    let pstem = if pending_simd_start >= 0 {
                        simd_variant_stem(span_slice(src, pending_simd_variant))
                    } else {
                        src[src.len..]
                    };
                    let can_chain = pending_simd_start >= 0 && cnt > 0 && pstem.len > 0 &&
                                    pstem == vstem;
                    if !can_chain {
                        flush_pending_simd(src, pending_simd_start, pending_simd_end, pending_simd_variant, pending_simd_flags, pending_simd_line, out);
                        pending_simd_start = pos;
                        pending_simd_line = unit_line;
                    }
                    pending_simd_end = endif_end;
                    if cnt > 0 {
                        pending_simd_variant = vname;
                        pending_simd_flags = vflags;
                    }
                    active_line = inner_line;
                    pos = after_endif;
                    continue;
                }

                // Non-SIMD top-level `#if...#endif` (e.g. `#ifdef _WIN32 __declspec(dllexport) #endif`).
                let cnt, in_name, in_flags = inspect_fns_in_block(src, next_p, endif_start);
                if cnt == 0 {
                    if pending_exp_start < 0 {
                        pending_exp_start = pos;
                        pending_exp_line = unit_line;
                    }
                    if has_ident(src, next_p, endif_start, "dllexport") ||
                       has_ident(src, next_p, endif_start, "visibility") {
                        pending_exp_dllexport = true;
                    }
                    active_line = inner_line;
                    pos = after_endif;
                    continue;
                }

                flush_pending_simd(src, pending_simd_start, pending_simd_end, pending_simd_variant, pending_simd_flags, pending_simd_line, out);

                if cnt == 1 {
                    var eff_start = pos;
                    var eff_line = unit_line;
                    var eff_flags = in_flags;
                    if pending_exp_start >= 0 {
                        eff_start = pending_exp_start;
                        eff_line = pending_exp_line;
                        if pending_exp_dllexport { eff_flags = eff_flags | FLAG_DLLEXPORT; }
                        pending_exp_start = -1;
                        pending_exp_dllexport = false;
                    }
                    push_code_fn(src, eff_start, endif_end, in_name, eff_flags, eff_line, out);
                } else {
                    var ip = next_p;
                    var tmp_line = unit_line;
                    while ip >= 0 && ip < endif_start {
                        ip = skip_trivia(src, ip, endif_start, true);
                        if ip >= endif_start { break; }
                        let hs, ob, fe, fn_sp, fflags = parse_one_fn(src, ip, endif_start, tmp_line);
                        if ob >= 0 && fn_sp.end > fn_sp.start {
                            push_code_fn(src, hs, fe, fn_sp, fflags, unit_line, out);
                        }
                        if fe <= ip { break; }
                        ip = fe;
                    }
                }
                active_line = inner_line;
                pos = after_endif;
                continue;
            }

            pos = next_p;
            continue;
        }

        let fn_line = active_line;
        let hdr_start, open_b, fn_end, fn_name, fn_flags = parse_one_fn(
            src, pos, end, active_line,
        );
        if open_b < 0 || fn_name.end <= fn_name.start {
            pending_exp_start = -1;
            pending_exp_dllexport = false;
            if fn_end <= pos { break; }
            pos = fn_end;
            continue;
        }

        var eff_flags = fn_flags;
        if pending_exp_dllexport {
            eff_flags = eff_flags | FLAG_DLLEXPORT;
        }

        if pending_simd_start >= 0 {
            if is_simd_dispatcher(src, pending_simd_variant, fn_name, open_b, fn_end) {
                var unit_start = pending_simd_start;
                var unit_line = pending_simd_line;
                if pending_exp_start >= 0 && pending_exp_start < unit_start {
                    unit_start = pending_exp_start;
                    unit_line = pending_exp_line;
                }
                if unit_line.end <= unit_line.start { unit_line = fn_line; }
                push_code_fn(src, unit_start, fn_end, fn_name, eff_flags | FLAG_SIMD, unit_line, out);
                pending_simd_start = -1;
                pending_simd_variant = Span { .. };
                pending_simd_flags = 0;
                pending_exp_start = -1;
                pending_exp_dllexport = false;
                pos = fn_end;
                continue;
            }

            flush_pending_simd(src, pending_simd_start, pending_simd_end, pending_simd_variant, pending_simd_flags, pending_simd_line, out);
        }

        var unit_start = hdr_start;
        var unit_line = fn_line;
        if pending_exp_start >= 0 {
            unit_start = pending_exp_start;
            if pending_exp_line.end > pending_exp_line.start {
                unit_line = pending_exp_line;
            }
            pending_exp_start = -1;
            pending_exp_dllexport = false;
        }
        push_code_fn(src, unit_start, fn_end, fn_name, eff_flags, unit_line, out);
        pos = fn_end;
    }

    flush_pending_simd(src, pending_simd_start, pending_simd_end, pending_simd_variant, pending_simd_flags, pending_simd_line, out);
}

fn reset_parsed_c(out: ParsedC&) {
    out.preamble = Span { .. };
    out.rt_impl = Span { .. };
    out.rt_threads = Span { .. };
    out.rt_os = Span { .. };
    out.runtime_ext = Span { .. };
    out.includes = Span { .. };
    out.gs_globals_block = Span { .. };
    out.is_standalone = false;
    out.has_gs_debug = false;
    out.uses_threads = false;
    out.tdecls.clear();
    out.pdata.clear();
    out.data_items.clear();
    out.ext_items.clear();
    out.protos.clear();
    out.fns.clear();
}

// Parses a Goose-generated C source buffer into zero-copy section spans and declaration lists.
fn parse_goose_c(src: const u8[:], out: ParsedC&) -> bool {
    reset_parsed_c(out);
    guard is_goose_c(src) else { return false; }

    let types_pos, types_after = find_line_marker(src, 0, src.len, "/* ---- types ---- */");
    guard types_pos >= 0 else { return false; }

    let data_pos, data_after = find_line_marker(src, types_after, src.len, "/* ---- data ---- */");
    guard data_pos >= 0 else { return false; }

    let inc_pos, inc_after = find_line_marker(src, data_after, src.len, "/* ---- includes ---- */");
    guard inc_pos >= 0 else { return false; }

    let ext_pos, ext_after = find_line_marker(
        src, inc_after, src.len, "/* ---- extern prototypes ---- */",
    );
    guard ext_pos >= 0 else { return false; }

    let proto_pos, proto_after = find_line_marker(
        src, ext_after, src.len, "/* ---- prototypes ---- */",
    );
    guard proto_pos >= 0 else { return false; }

    let code_pos, code_after = find_line_marker(
        src, proto_after, src.len, "/* ---- code ---- */",
    );
    guard code_pos >= 0 else { return false; }

    // Locate optional standalone runtime sections (`runtime_impl.h`, `runtime_threads.h`) before `types`.
    let impl_pos = find_banner_pos(
        src,
        0,
        types_pos,
        "/* ==== runtime_impl.h ==== */",
        "/* Goose runtime: implementation",
        "/* Goose runtime \xE2\x80\x94 what runtime.h declares",
    );
    let thr_search_from = if impl_pos >= 0 { impl_pos + 1 } else { 0 };
    let thr_pos = find_banner_pos(
        src,
        thr_search_from,
        types_pos,
        "/* ==== runtime_threads.h ==== */",
        "/* Goose runtime: threads",
        "/* Goose runtime \xE2\x80\x94 threads",
    );

    var pre_end = types_pos;
    if impl_pos >= 0 && impl_pos < pre_end { pre_end = impl_pos; }
    if thr_pos >= 0 && thr_pos < pre_end { pre_end = thr_pos; }
    out.preamble = Span { start: 0, end: pre_end };

    if impl_pos >= 0 {
        let impl_end = if thr_pos >= 0 && thr_pos > impl_pos { thr_pos } else { types_pos };
        out.rt_impl = Span { start: impl_pos, end: impl_end };
    }
    if thr_pos >= 0 {
        out.rt_threads = Span { start: thr_pos, end: types_pos };
    }

    // Locate `runtime_ext.h` and optional standalone `runtime_os.h` between `data` and `includes`.
    let rtext_pos = find_banner_pos(
        src,
        data_after,
        inc_pos,
        "/* ==== runtime_ext.h ==== */",
        "/* Goose runtime: extern-fn support",
        "",
    );
    let rtos_search_from = if rtext_pos >= 0 { rtext_pos + 1 } else { data_after };
    let rtos_pos = find_banner_pos(
        src,
        rtos_search_from,
        inc_pos,
        "/* ==== runtime_os.h ==== */",
        "/* Goose runtime: OS",
        "/* Goose runtime: the OS primitives",
    );

    var data_end = inc_pos;
    if rtext_pos >= 0 && rtext_pos < data_end { data_end = rtext_pos; }
    if rtos_pos >= 0 && rtos_pos < data_end { data_end = rtos_pos; }

    if rtext_pos >= 0 {
        let rtext_end = if rtos_pos >= 0 && rtos_pos > rtext_pos { rtos_pos } else { inc_pos };
        out.runtime_ext = Span { start: rtext_pos, end: rtext_end };
    }
    if rtos_pos >= 0 {
        out.rt_os = Span { start: rtos_pos, end: inc_pos };
    }

    out.includes = Span { start: inc_after, end: ext_pos };

    let has_separate = scan_preamble_flags(src, out.preamble.start, out.preamble.end, out);
    out.is_standalone = !has_separate || out.rt_impl.end > out.rt_impl.start ||
                        out.rt_threads.end > out.rt_threads.start || out.rt_os.end > out.rt_os.start;

    parse_types_section(src, types_after, data_pos, out);
    parse_data_section(src, data_after, data_end, out);
    parse_ext_section(src, ext_after, proto_pos, out);
    parse_protos_section(src, proto_after, code_pos, out);
    parse_code_section(src, code_after, src.len, out);
    return true;
}
