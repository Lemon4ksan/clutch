// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Parser and O(1) lookup table for `gs_globals_t` fields to emit per-field `GS_GL` accessors.
namespace clutch;

import std;
import core.bytes;
import core.hash;
import .scanner;

struct GlobalsField {
    type_span: Span = Span { .. },
    name_span: Span = Span { .. },
    hash:      u64  = 0,
}

root struct GlobalsFieldTable {
    entries: GlobalsField[>..] = [],
    buckets: i64[>..]          = [],
    mask:    u64               = 0,
}

fn reset_globals_field_table(out: GlobalsFieldTable&) {
    out.entries.clear();
    out.buckets.clear();
    out.mask = 0;
}

fn trim_span(src: const u8[:], start: i64, end: i64) -> Span {
    let n = src.len;
    var s = max(0, start);
    var e = min(n, end);
    while s < e {
        guard s >= 0 && s < src.len && is_ascii_space(src[s]) else { break; }
        s++;
    }
    while e > s {
        let last = e - 1;
        guard last >= 0 && last < src.len && is_ascii_space(src[last]) else { break; }
        e = last;
    }
    return Span { start: s, end: e };
}

fn find_globals_struct_body(src: const u8[:], gb_sp: Span) -> Span {
    let lim = min(gb_sp.end, src.len);
    var pos = max(0, gb_sp.start);
    var found_typedef = false;
    while pos < lim {
        let id_sp = next_c_ident(src, pos, lim);
        if id_sp.end <= id_sp.start { break; }
        let id = span_slice(src, id_sp);
        if id == "typedef" {
            found_typedef = true;
            pos = id_sp.end;
            break;
        }
    }
    guard found_typedef else { return Span { .. }; }

    var open_b: i64 = -1;
    var i = pos;
    while i < lim {
        let np = step_c_noncode(src, i, lim, false);
        if np != i {
            i = np;
            continue;
        }
        guard i >= 0 && i < src.len else { break; }
        if src[i] == '{' {
            open_b = i;
            break;
        }
        if src[i] == ';' { return Span { .. }; }
        i++;
    }
    guard open_b >= 0 else { return Span { .. }; }
    let close_b = skip_balanced(src, open_b, lim, '{', '}');
    guard close_b > open_b + 1 && close_b <= lim else { return Span { .. }; }
    // Verify this typedef defines `gs_globals_t`.
    let tail_id = next_c_ident(src, close_b, lim);
    guard span_slice(src, tail_id) == "gs_globals_t" else { return Span { .. }; }
    return Span { start: open_b + 1, end: close_b - 1 };
}

fn is_simple_globals_field_decl(src: const u8[:], start: i64, end: i64) -> bool {
    var i = max(0, start);
    let lim = min(src.len, end);
    while i < lim {
        let np = step_c_noncode(src, i, lim, false);
        if np != i {
            i = np;
            continue;
        }
        guard i >= 0 && i < src.len else { break; }
        let c = src[i];
        if c == '[' || c == '(' || c == ',' || c == ':' || c == '{' || c == '}' {
            return false;
        }
        i++;
    }
    return true;
}

fn next_struct_field_semi(src: const u8[:], start: i64, lim: i64) -> i64 {
    var i = start;
    var depth: i64 = 0;
    while i < lim {
        let np = step_c_noncode(src, i, lim, false);
        if np != i {
            i = np;
            continue;
        }
        guard i >= 0 && i < src.len else { break; }
        let c = src[i];
        if c == '{' || c == '(' || c == '[' {
            depth++;
        } else if c == '}' || c == ')' || c == ']' {
            if depth > 0 { depth--; }
        } else if c == ';' && depth == 0 {
            return i;
        }
        i++;
    }
    return -1;
}

fn lookup_globals_field(gt: const GlobalsFieldTable&, src: const u8[:], ident: const u8[:]) -> i64 {
    guard gt.buckets.len > 0 && ident.len > 0 else { return -1; }
    let h = fnv1a_64(ident);
    var slot = (h & gt.mask) as i64;
    for _ in gt.buckets.len {
        if slot < 0 || slot >= gt.buckets.len { break; }
        let idx = gt.buckets[slot];
        if idx < 0 || idx >= gt.entries.len { return -1; }
        let e .= gt.entries[idx];
        if e.hash == h && span_slice(src, e.name_span) == ident {
            return idx;
        }
        slot = ((slot as u64 + 1) & gt.mask) as i64;
    }
    return -1;
}

fn parse_globals_fields(src: const u8[:], gb_sp: Span, out: GlobalsFieldTable&) {
    reset_globals_field_table(out);
    guard gb_sp.end > gb_sp.start else { return; }
    let body = find_globals_struct_body(src, gb_sp);
    guard body.end > body.start else { return; }

    let lim = min(body.end, src.len);
    var pos = body.start;
    while pos < lim {
        pos = skip_trivia(src, pos, lim, true);
        if pos >= lim { break; }
        let semi = next_struct_field_semi(src, pos, lim);
        if semi < 0 { break; }
        if is_simple_globals_field_decl(src, pos, semi) {
            let name_sp = last_top_ident(src, pos, semi, false);
            let name_s = span_slice(src, name_sp);
            let type_sp = trim_span(src, pos, name_sp.start);
            if name_s.len > 0 && type_sp.end > type_sp.start {
                out.entries.push(GlobalsField {
                    type_span: type_sp,
                    name_span: name_sp,
                    hash:      fnv1a_64(name_s),
                });
            }
        }
        pos = semi + 1;
    }

    guard out.entries.len > 0 else { return; }
    let cap = pow2_cap(out.entries.len);
    for _ in cap { out.buckets.push(-1); }
    out.mask = (cap - 1) as u64;
    for ei in out.entries.len {
        let nm = span_slice(src, out.entries[ei].name_span);
        if lookup_globals_field(out, src, nm) < 0 {
            insert_hash_bucket(out.buckets, out.mask, out.entries[ei].hash, ei);
        }
    }
}

fn emit_globals_accessors(src: const u8[:], gt: const GlobalsFieldTable&, out: u8[>..]&) {
    for &gf in gt.entries {
        let ty = span_slice(src, gf.type_span);
        let nm = span_slice(src, gf.name_span);
        out.append(ty);
        if ty.len > 0 && ty[ty.len - 1] != '*' {
            out.push(' ');
        }
        out.append("*gs_gl_ptr_");
        out.append(nm);
        out.append("(void) { return &GS_GL->");
        out.append(nm);
        out.append("; }\n");
    }
}
