// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Streaming zero-copy C shard emitter with per-shard filtered tdecls, GS_GL, consts, and protos.
namespace clutch;

import std;
import os;
import core.bytes;
import core.hash;
import core.path;
import .scanner;
import .canon;
import .spec_canon;
import .globals_canon;
import .type_closure;
import .partition;

struct EmittedShard {
    name:           u8[..96] = [],
    ns:             PathRef  = PathRef { .. },
    kind:           i32      = SHARD_CODE,
    c_path:         PathRef  = PathRef { .. },
    content_sha256: u8[..64] = [],
    c_bytes:        i64      = 0,
    fn_count:       i64      = 0,
}

struct EmitOptions {
    out_dir:               const u8[:] = "",
    src_subdir:            const u8[:] = "",
    header_include_rel:    const u8[:] = "common_rt.h",
    common_rt_out_path:    const u8[:] = "",
    max_consts_shard_mb:   i64         = 4,
    emit_files:            bool        = true,
    inject_shared_exports: bool        = false,
}

struct SpecFamilyStat {
    base_name: u8[..128] = [],
    ns:        u8[..64]  = [],
    specs:     i64       = 0,
    c_bytes: i64 = 0, }

root struct EmitResult {
    path_arena:         PathOverflowArena = PathOverflowArena { .. },
    common_rt_path:     PathRef           = PathRef { .. },
    common_rt_sha256:   u8[..64]          = [],
    shards:             EmittedShard[>..] = [],
    spec_families_json: u8[>..]           = [],
}

fn reset_emit_result(out: EmitResult&) {
    path_overflow_reset(out.path_arena);
    path_ref_clear(out.common_rt_path);
    out.common_rt_sha256.clear();
    out.shards.clear();
    out.spec_families_json.clear();
}

struct IdentMapEntry {
    name: Span = Span { .. },
    idx:  i64  = -1,
    hash: u64  = 0,
}

root struct IdentIndex {
    entries: IdentMapEntry[>..] = [],
    buckets: i64[>..]           = [],
    mask: u64 = 0, }

fn build_ident_index_init(idx: IdentIndex&, expected: i64) {
    idx.entries.clear();
    idx.buckets.clear();
    var cap: i64 = 32;
    while cap < expected * 2 + 8 {
        cap *= 2;
    }
    idx.mask = (cap - 1) as u64;
    for _ in cap { idx.buckets.push(-1); }
}

fn ident_index_put(idx: IdentIndex&, src: const u8[:], name_sp: Span, val: i64) {
    let s = span_slice(src, name_sp);
    guard s.len > 0 else { return; }
    let h = fnv1a_64(s);
    var slot = (h & idx.mask) as i64;
    for _ in idx.buckets.len {
        if slot < 0 || slot >= idx.buckets.len { return; }
        let ei = idx.buckets[slot];
        if ei < 0 {
            let ni = idx.entries.len;
            idx.entries.push(IdentMapEntry { name: name_sp, idx: val, hash: h });
            idx.buckets[slot] = ni;
            return;
        }
        if ei >= idx.entries.len { return; }
        if idx.entries[ei].hash == h && span_slice(src, idx.entries[ei].name) == s {
            return;
        }
        slot = ((slot as u64 + 1) & idx.mask) as i64;
    }
}

fn ident_index_get(idx: const IdentIndex&, src: const u8[:], s: const u8[:]) -> i64 {
    guard idx.buckets.len > 0 && s.len > 0 else { return -1; }
    let h = fnv1a_64(s);
    var slot = (h & idx.mask) as i64;
    for _ in idx.buckets.len {
        if slot < 0 || slot >= idx.buckets.len { return -1; }
        let ei = idx.buckets[slot];
        if ei < 0 || ei >= idx.entries.len { return -1; }
        if idx.entries[ei].hash == h && span_slice(src, idx.entries[ei].name) == s {
            return idx.entries[ei].idx;
        }
        slot = ((slot as u64 + 1) & idx.mask) as i64;
    }
    return -1;
}

fn is_core_rt_tdecl_name(name: const u8[:]) -> bool {
    return name == "gs_rhdr" || name == "gs_rref" || name == "sl_u8";
}

// Rewrites `static GS_TLS` and Goose v2026.8 `GS_PROGRAM_SHARED GS_TLS` runtime vars to `extern GS_TLS`.
fn try_rewrite_rt_tls_decl(t: const u8[:], out: u8[>..]&) -> bool {
    var rest = t;
    if rest.len >= 14 && starts_with(rest, "static GS_TLS ") {
        rest = rest[14..];
    } else if rest.len >= 25 && starts_with(rest, "GS_PROGRAM_SHARED GS_TLS ") {
        rest = rest[25..];
    } else {
        return false;
    }
    if rest == "gs_stack *gs_stks;" || rest == "int64_t gs_nstks;" || rest == "void *gs_gl;" {
        out.append("extern GS_TLS ");
        out.append(rest);
        out.push('\n');
        return true;
    }
    return false;
}

// Rewrites `#define GS_DEBUG ...` out and rewrites `static`/`GS_PROGRAM_SHARED` TLS vars to `extern GS_TLS`.
fn emit_rewritten_preamble(src: const u8[:], preamble_sp: Span, is_standalone: bool, out: u8[>..]&) {
    let text = span_slice(src, preamble_sp);
    var injected_sep = !is_standalone;
    var rem = text;
    while rem.len > 0 {
        let line, rest = take_next_line(rem);
        rem = rest;
        let t = trim_ascii(line);
        // Normalize per-target filename in Goose's banner comment so `common_rt.h` hashes identically
        // across different test files / executables for cross-test `.o` cache reuse.
        if t.len >= 40 && t[0] == '/' && t[1] == '*' && starts_with(t[2..], " Generated by the Goose compiler from ") {
            out.push('/');
            out.push('*');
            out.append(" Generated by the Goose compiler. Do not edit.");
            if t.len >= 2 && t[t.len - 2] == '*' && t[t.len - 1] == '/' {
                out.push(' ');
                out.push('*');
                out.push('/');
            }
            out.push('\n');
            continue;
        }
        // Strip `#define GS_DEBUG ...` so per-shard `-DGS_DEBUG=1` controls debug builds cleanly.
        if starts_with(t, "#define GS_DEBUG ") || t == "#define GS_DEBUG" {
            continue;
        }
        if !injected_sep && t.len >= 17 && t[0] == '/' && t[1] == '*' && starts_with(t[2..], " Goose runtime:") {
            out.append("#define GS_SEPARATE_RUNTIME 1\n");
            injected_sep = true;
        }
        if try_rewrite_rt_tls_decl(t, out) {
            continue;
        }
        out.append(line);
        out.push('\n');
    }
}

fn strip_static_prefix(s: const u8[:]) -> const u8[:] {
    if s.len >= 7 && starts_with(s, "static ") {
        return trim_ascii(s[7..]);
    }
    return s;
}

fn emit_strip_static_and_inline(text: const u8[:], strip_inline: bool, out: u8[>..]&) {
    var cur = text;
    // Preserve leading whitespace/newlines.
    while cur.len > 0 && is_ascii_space(cur[0]) {
        out.push(cur[0]);
        cur = cur[1..];
    }
    if cur.len >= 7 && starts_with(cur, "static ") {
        cur = cur[7..];
        while cur.len > 0 && is_horiz_space(cur[0]) { cur = cur[1..]; }
    }
    if strip_inline && cur.len >= 10 && starts_with(cur, "GS_INLINE ") {
        cur = cur[10..];
        while cur.len > 0 && is_horiz_space(cur[0]) { cur = cur[1..]; }
    }
    out.append(cur);
}

fn emit_data_extern_decl(src: const u8[:], d: const DeclItem&, out: u8[>..]&) {
    if d.kind == DECL_SCALAR_CONST {
        // Keep scalar static const per shard so compiler folds immediates.
        out.append(span_slice(src, d.span));
        out.push('\n');
        return;
    }
    let full = span_slice(src, d.span);
    if d.kind == DECL_AGG_CONST {
        let eq = find_decl_eq_outside_str(full);
        if eq > 0 && eq <= full.len {
            let lhs = strip_static_prefix(trim_ascii(full[..eq]));
            out.append("extern ");
            out.append(lhs);
            out.append(";\n");
            return;
        }
    }
    var cur = strip_static_prefix(trim_ascii(full));
    let eq = find_decl_eq_outside_str(cur);
    if eq > 0 && eq <= cur.len {
        cur = trim_ascii(cur[..eq]);
    }
    out.append("extern ");
    out.append(cur);
    if cur.len == 0 || cur[cur.len - 1] != ';' {
        out.push(';');
    }
    out.push('\n');
}

fn emit_globals_block(src: const u8[:], gb_sp: Span, is_extern: bool, out: u8[>..]&) {
    var rem = span_slice(src, gb_sp);
    while rem.len > 0 {
        let line, rest = take_next_line(rem);
        rem = rest;
        let t = trim_ascii(line);
        if t.len >= 20 && starts_with(t, "static gs_globals_t ") {
            if is_extern { out.append("extern "); }
            out.append(t[7..]);
            out.push('\n');
        } else {
            out.append(line);
            out.push('\n');
        }
    }
}

fn emit_common_rt_header(
    src:        const u8[:],
    parsed:     const ParsedC&,
    core_flags: u8[>..]&,
    out_buf:    u8[>..]&,
) {
    out_buf.clear();
    out_buf.append("#pragma once\n");
    let pre_end = if parsed.is_standalone && parsed.rt_impl.start > parsed.preamble.start {
        parsed.rt_impl.start
    } else {
        parsed.preamble.end
    };
    emit_rewritten_preamble(src, Span { start: parsed.preamble.start, end: pre_end }, parsed.is_standalone, out_buf);

    // Emit pinned core types needed by runtime_ext.h (`gs_rhdr`, `gs_rref`, `sl_u8`).
    let nt = min(parsed.tdecls.len, core_flags.len);
    var any_core = false;
    for i in nt {
        let nm = span_slice(src, parsed.tdecls[i].name);
        if is_core_rt_tdecl_name(nm) {
            core_flags[i] = 1;
            any_core = true;
        }
    }
    if any_core {
        out_buf.append("\n#pragma pack(push, 1)\n");
        for i in nt {
            if core_flags[i] != 0 {
                out_buf.append(span_slice(src, parsed.tdecls[i].span));
                out_buf.push('\n');
            }
        }
        out_buf.append("#pragma pack(pop)\n");
    }

    if parsed.runtime_ext.end > parsed.runtime_ext.start {
        out_buf.push('\n');
        out_buf.append(span_slice(src, parsed.runtime_ext));
        out_buf.push('\n');
    }
}

fn emit_ext_item_decl(src: const u8[:], ei: const DeclItem&, out: u8[>..]&) {
    let full = span_slice(src, ei.span);
    if ei.kind == DECL_DL_PTR {
        out.append("extern ");
        out.append(strip_static_prefix(trim_ascii(full)));
        out.push('\n');
    } else if ei.kind == DECL_DL_CALL {
        out.append("static inline ");
        out.append(strip_static_prefix(trim_ascii(full)));
        out.push('\n');
    } else if ei.kind != DECL_DL_TABLE {
        out.append(full);
        out.push('\n');
    }
}

fn mark_ext_deps_in_span(
    src:      const u8[:],
    sp:       Span,
    ext_idx:  const IdentIndex&,
    used_ext: u8[>..]&,
) {
    var pos = sp.start;
    let lim = sp.end;
    while pos < lim {
        let id_sp = next_c_ident(src, pos, lim);
        if id_sp.end <= id_sp.start { break; }
        let id = span_slice(src, id_sp);
        let ei = ident_index_get(ext_idx, src, id);
        if ei >= 0 && ei < used_ext.len {
            used_ext[ei] = 1;
        }
    }
}

fn emit_shard_path_str(out_dir: const u8[:], src_subdir: const u8[:], filename: const u8[:], out: u8[>..]&) {
    out.clear();
    if out_dir.len > 0 {
        out.append(out_dir);
        if out.len > 0 && out[out.len - 1] != '/' && out[out.len - 1] != '\\' {
            out.push('/');
        }
    }
    if src_subdir.len > 0 {
        out.append(src_subdir);
        if out.len > 0 && out[out.len - 1] != '/' && out[out.len - 1] != '\\' {
            out.push('/');
        }
    }
    out.append(filename);
}

fn decl_idx_gt(src: const u8[:], sc: const SpecCanonTable&, items: const DeclItem[:], use_spec: bool, a: i64, b: i64) -> bool {
    guard a >= 0 && a < items.len && b >= 0 && b < items.len else { return false; }
    let an = span_slice(src, items[a].name);
    let bn = span_slice(src, items[b].name);
    if !use_spec { return slice_gt(an, bn); }
    let ai = lookup_spec_canon(sc, src, an);
    let bi = lookup_spec_canon(sc, src, bn);
    let ae = if ai >= 0 { spec_canon_name(sc, ai) } else { an };
    let be = if bi >= 0 { spec_canon_name(sc, bi) } else { bn };
    return slice_gt(ae, be);
}

fn sort_decl_indices(src: const u8[:], sc: const SpecCanonTable&, items: const DeclItem[:], use_spec: bool, order: i64[>..]&) {
    let n = order.len;
    var gap: i64 = n / 2;
    while gap > 0 {
        for i in gap..n {
            let cur = order[i];
            var j: i64 = i;
            let lim = order.len;
            while j >= gap && j < lim {
                let prev = j - gap;
                if prev < 0 || prev >= order.len { break; }
                if !decl_idx_gt(src, sc, items, use_spec, order[prev], cur) { break; }
                order[j] = order[prev];
                j = prev;
            }
            if j >= 0 && j < order.len { order[j] = cur; }
        }
        gap /= 2;
    }
}

fn emit_proto_rewritten(
    src:     const u8[:],
    sc:      const SpecCanonTable&,
    proto:   const DeclItem&,
    scratch: u8[>..]&,
    out:     u8[>..]&,
) {
    let orig = span_slice(src, proto.name);
    let sci = lookup_spec_canon(sc, src, orig);
    if sci < 0 {
        emit_strip_static_and_inline(span_slice(src, proto.span), true, out);
        out.push('\n');
        return;
    }
    scratch.clear();
    if proto.name.start >= proto.span.start && proto.name.end <= proto.span.end {
        scratch.append(span_slice(src, Span { start: proto.span.start, end: proto.name.start }));
        scratch.append(spec_canon_name(sc, sci));
        scratch.append(span_slice(src, Span { start: proto.name.end, end: proto.span.end }));
    } else {
        var pos = proto.span.start;
        let lim = proto.span.end;
        var last_copy = pos;
        while pos < lim {
            let id_sp = next_c_ident(src, pos, lim);
            if id_sp.end <= id_sp.start { break; }
            if span_slice(src, id_sp) == orig {
                if id_sp.start > last_copy {
                    scratch.append(span_slice(src, Span { start: last_copy, end: id_sp.start }));
                }
                scratch.append(spec_canon_name(sc, sci));
                last_copy = id_sp.end;
            }
        }
        if last_copy < lim {
            scratch.append(span_slice(src, Span { start: last_copy, end: lim }));
        }
    }
    emit_strip_static_and_inline(scratch[..], true, out);
    out.push('\n');
}

fn emit_data_def_rewritten(src: const u8[:], sc: const SpecCanonTable&, sp: Span, scratch: u8[>..]&, out: u8[>..]&) {
    var pos = sp.start;
    let lim = sp.end;
    var last_copy = pos;
    scratch.clear();
    var changed = false;
    while pos < lim {
        let id_sp = next_c_ident(src, pos, lim);
        if id_sp.end <= id_sp.start { break; }
        if is_member_access_ident(src, sp.start, id_sp.start) { continue; }
        let sci = lookup_spec_canon(sc, src, span_slice(src, id_sp));
        if sci >= 0 {
            changed = true;
            if id_sp.start > last_copy {
                scratch.append(span_slice(src, Span { start: last_copy, end: id_sp.start }));
            }
            scratch.append(spec_canon_name(sc, sci));
            last_copy = id_sp.end;
        }
    }
    if changed {
        if last_copy < lim {
            scratch.append(span_slice(src, Span { start: last_copy, end: lim }));
        }
        emit_strip_static_and_inline(scratch[..], false, out);
    } else {
        emit_strip_static_and_inline(span_slice(src, sp), false, out);
    }
    out.push('\n');
}

fn try_match_gs_gl_field(
    src:       const u8[:],
    after_pos: i64,
    lim:       i64,
    gl_fields: const GlobalsFieldTable&,
) -> i64, Span {
    let eff_lim = min(lim, src.len);
    var p = max(0, after_pos);
    while p < eff_lim {
        if p < 0 || p >= src.len { return -1, Span { .. }; }
        if !is_horiz_space(src[p]) { break; }
        p++;
    }
    let p_next = p + 1;
    guard p >= 0 && p < src.len && p_next >= 0 && p_next < eff_lim && p_next < src.len else {
        return -1, Span { .. };
    }
    if src[p] != '-' || src[p_next] != '>' {
        return -1, Span { .. };
    }
    p += 2;
    while p < eff_lim {
        if p < 0 || p >= src.len { return -1, Span { .. }; }
        if !is_horiz_space(src[p]) { break; }
        p++;
    }
    guard p >= 0 && p < eff_lim && p < src.len else {
        return -1, Span { .. };
    }
    if !is_c_ident_start(src[p]) {
        return -1, Span { .. };
    }
    let f_start = p;
    p++;
    while p < eff_lim {
        if p < 0 || p >= src.len { break; }
        if !is_c_ident_cont(src[p]) { break; }
        p++;
    }
    let fld_sp = Span { start: f_start, end: p };
    let gfi = lookup_globals_field(gl_fields, src, span_slice(src, fld_sp));
    return gfi, fld_sp;
}

fn try_rewrite_gs_gl_ident(
    src:            const u8[:],
    id_sp:          Span,
    lim:            i64,
    gl_fields:      const GlobalsFieldTable&,
    used_gl_fields: u8[>..]&,
    rewrite_gs_gl:  bool,
    write_body:     bool,
    uses_gs_gl:     bool&,
    pos:            i64&,
    last_copy:      i64&,
    out_rewritten:  u8[>..]&,
) -> bool {
    if rewrite_gs_gl {
        let gfi, fld_sp = try_match_gs_gl_field(src, id_sp.end, lim, gl_fields);
        if gfi >= 0 && gfi < used_gl_fields.len {
            used_gl_fields[gfi] = 1;
            if write_body {
                if id_sp.start > last_copy {
                    out_rewritten.append(span_slice(src, Span { start: last_copy, end: id_sp.start }));
                }
                out_rewritten.append("(*gs_gl_ptr_");
                out_rewritten.append(span_slice(src, fld_sp));
                out_rewritten.append("())");
                last_copy = fld_sp.end;
            }
            pos = fld_sp.end;
            return true;
        }
    }
    uses_gs_gl = true;
    return false;
}

// Rewrites identifiers inside `body_span` (skipping strings/comments) for canonical constants,
// canonicalized specialization functions, and per-field `GS_GL->field` accessors while recording
// used consts, protos, globals, `GS_GL`, and type-seed identifiers.
fn scan_and_rewrite_span(
    src:            const u8[:],
    sp:             Span,
    canon:          const CanonTable&,
    spec_canon:     const SpecCanonTable&,
    gl_fields:      const GlobalsFieldTable&,
    proto_idx:      const IdentIndex&,
    global_idx:     const IdentIndex&,
    ext_idx:        const IdentIndex&,
    used_consts:    u8[>..]&,
    used_protos:    u8[>..]&,
    used_globals:   u8[>..]&,
    used_ext:       u8[>..]&,
    used_gl_fields: u8[>..]&,
    uses_gs_gl:     bool&,
    rewrite_gs_gl:  bool,
    type_seeds:     u8[>..]&,
    out_rewritten:  u8[>..]&,
    write_body:     bool,
) {
    var pos = sp.start;
    let lim = sp.end;
    var last_copy = pos;
    while pos < lim {
        let id_sp = next_c_ident(src, pos, lim);
        if id_sp.end <= id_sp.start { break; }
        if is_member_access_ident(src, sp.start, id_sp.start) { continue; }
        let id = span_slice(src, id_sp);

        if id == "GS_GL" {
            if try_rewrite_gs_gl_ident(
                src, id_sp, lim, gl_fields, used_gl_fields, rewrite_gs_gl, write_body,
                uses_gs_gl, pos, last_copy, out_rewritten,
            ) {
                continue;
            }
        } else if id == "gs_globals_main" {
            uses_gs_gl = true;
        }
        let ci = lookup_canon(canon, src, id);
        if ci >= 0 && ci < used_consts.len && ci < canon.entries.len {
            used_consts[ci] = 1;
            if write_body {
                if id_sp.start > last_copy {
                    out_rewritten.append(span_slice(src, Span { start: last_copy, end: id_sp.start }));
                }
                out_rewritten.append(canon.entries[ci].canon_name[..]);
                last_copy = id_sp.end;
            }
            continue;
        }
        let sci = lookup_spec_canon(spec_canon, src, id);
        if sci >= 0 {
            if write_body {
                if id_sp.start > last_copy {
                    out_rewritten.append(span_slice(src, Span { start: last_copy, end: id_sp.start }));
                }
                out_rewritten.append(spec_canon_name(spec_canon, sci));
                last_copy = id_sp.end;
            }
            let pi = ident_index_get(proto_idx, src, id);
            if pi >= 0 && pi < used_protos.len {
                used_protos[pi] = 1;
            }
            continue;
        }
        let pi = ident_index_get(proto_idx, src, id);
        if pi >= 0 && pi < used_protos.len {
            used_protos[pi] = 1;
            continue;
        }
        let gi = ident_index_get(global_idx, src, id);
        if gi >= 0 && gi < used_globals.len {
            used_globals[gi] = 1;
            continue;
        }
        let ei = ident_index_get(ext_idx, src, id);
        if ei >= 0 && ei < used_ext.len {
            used_ext[ei] = 1;
            continue;
        }
        if !is_c_type_keyword(id) {
            type_seeds.append(id);
            type_seeds.push('\n');
        }
    }
    if write_body && last_copy < lim {
        out_rewritten.append(span_slice(src, Span { start: last_copy, end: lim }));
    }
}

fn scan_types_in_span(src: const u8[:], sp: Span, type_seeds: u8[>..]&) {
    var pos = sp.start;
    let lim = sp.end;
    while pos < lim {
        let id_sp = next_c_ident(src, pos, lim);
        if id_sp.end <= id_sp.start { break; }
        let id = span_slice(src, id_sp);
        if !is_c_type_keyword(id) {
            type_seeds.append(id);
            type_seeds.push('\n');
        }
    }
}

// Emits a single function unit, stripping `static ` and `GS_INLINE ` from the external function header.
// For `FLAG_SIMD` multi-version units (`#if GS_SIMD ... #endif` variants followed by dispatcher),
// preserves `static` on internal SIMD variants and strips `static`/`GS_INLINE` on the dispatcher header.
fn emit_fn_unit_header_rewritten(
    rewritten:             const u8[:],
    f:                     const DeclItem&,
    is_entry_shard:        bool,
    inject_shared_exports: bool,
    out:                   u8[>..]&,
) {
    if (f.flags & FLAG_SIMD) != 0 {
        // Find the last `#endif` before the dispatcher function body.
        var last_endif: i64 = -1;
        let rlen = rewritten.len;
        var pos: i64 = 0;
        while pos >= 0 && pos < rlen {
            let nl = index_of_byte(rewritten[pos..], '\n');
            let le = if nl >= 0 && pos + nl <= rewritten.len { pos + nl } else { rewritten.len };
            let lt = trim_ascii(span_slice(rewritten, Span { start: pos, end: le }));
            if starts_with(lt, "#endif") {
                // Only treat `#endif` at brace depth 0 (col 0) before the dispatcher.
                if pos == 0 || rewritten[pos] == '#' {
                    let after = if le < rewritten.len { le + 1 } else { le };
                    let rest_t = trim_ascii(span_slice(rewritten, Span { start: after, end: rewritten.len }));
                    if starts_with(rest_t, "static ") {
                        last_endif = after;
                    }
                }
            }
            pos = if nl >= 0 { pos + nl + 1 } else { rewritten.len };
        }
        if last_endif > 0 && last_endif < rewritten.len {
            out.append(rewritten[..last_endif]);
            emit_strip_static_and_inline(rewritten[last_endif..], true, out);
            return;
        }
    }

    if is_entry_shard {
        if inject_shared_exports && (f.flags & FLAG_STATIC) == 0 && (f.flags & FLAG_DLLEXPORT) == 0 {
            let trimmed = trim_ascii(rewritten);
            if !starts_with(trimmed, "int main(") && index_of(trimmed, "__declspec(dllexport)") < 0 {
                out.append("#ifdef _WIN32\n__declspec(dllexport)\n#else\n__attribute__((visibility(\"default\")))\n#endif\n");
            }
        }
        if f.kind == DECL_THUNK_FN {
            emit_strip_static_and_inline(rewritten, true, out);
            return;
        }
        out.append(rewritten);
        return;
    }

    emit_strip_static_and_inline(rewritten, true, out);
}

fn build_spec_families_json(src: const u8[:], parsed: const ParsedC&, out: u8[>..]&) {
    out.clear();
    var fams: SpecFamilyStat[>..] = [];
    for &f in parsed.fns {
        if f.kind != DECL_FN { continue; }
        let cname = span_slice(src, f.name);
        let bname = base_spec_name(cname);
        let ns = extract_namespace(cname);
        let sz = max(0, f.span.end - f.span.start);
        var found: i64 = -1;
        for i in fams.len {
            if fams[i].base_name[..] == bname {
                found = i;
                break;
            }
        }
        if found >= 0 {
            fams[found].specs++;
            fams[found].c_bytes += sz;
        } else {
            var st = SpecFamilyStat { specs: 1, c_bytes: sz, .. };
            set_bounded(st.base_name, bname);
            set_bounded(st.ns, ns);
            fams.push(st);
        }
    }

    // Sort by c_bytes descending (shell sort).
    let n_fams = fams.len;
    var gap: i64 = n_fams / 2;
    while gap > 0 {
        for i in gap..n_fams {
            let cur = fams[i];
            var j: i64 = i;
            let lim = fams.len;
            while j >= gap && j < lim {
                let prev = j - gap;
                if prev < 0 || prev >= fams.len || fams[prev].c_bytes >= cur.c_bytes { break; }
                fams[j] = fams[prev];
                j = prev;
            }
            if j >= 0 && j < fams.len { fams[j] = cur; }
        }
        gap /= 2;
    }

    let top = min(fams.len, 50);
    out.append("[");
    for i in top {
        if i > 0 { out.push(','); }
        out.append("{\"name\":\"");
        append_json_escaped(out, fams[i].base_name[..]);
        out.append("\",\"ns\":\"");
        append_json_escaped(out, fams[i].ns[..]);
        out.append("\",\"specs\":");
        append_i64(out, fams[i].specs);
        out.append(",\"c_bytes\":");
        append_i64(out, fams[i].c_bytes);
        out.push('}');
    }
    out.append("]");
}

fn emit_tdecl_order(
    src:              const u8[:],
    parsed:           const ParsedC&,
    core_tdecl_flags: const u8[:],
    tdecl_order:      const i64[:],
    out_buf:          u8[>..]&,
) {
    if tdecl_order.len == 0 { return; }
    out_buf.append("#pragma pack(push, 1)\n");
    for ti in tdecl_order {
        if ti >= 0 && ti < core_tdecl_flags.len && ti < parsed.tdecls.len && core_tdecl_flags[ti] == 0 {
            out_buf.append(span_slice(src, parsed.tdecls[ti].span));
            out_buf.push('\n');
        }
    }
    out_buf.append("#pragma pack(pop)\n");
}

fn emit_sorted_ext_group(
    src:         const u8[:],
    parsed:      const ParsedC&,
    spec_canon:  const SpecCanonTable&,
    used_ext:    const u8[:],
    want_dl_ptr: bool,
    order:       i64[>..]&,
    out_buf:     u8[>..]&,
) {
    order.clear();
    let ne = min(parsed.ext_items.len, used_ext.len);
    for ei in ne {
        let is_ptr = parsed.ext_items[ei].kind == DECL_DL_PTR;
        if used_ext[ei] != 0 && is_ptr == want_dl_ptr {
            order.push(ei);
        }
    }
    sort_decl_indices(src, spec_canon, parsed.ext_items[..], false, order);
    for ei in order {
        if ei >= 0 && ei < parsed.ext_items.len {
            emit_ext_item_decl(src, parsed.ext_items[ei], out_buf);
        }
    }
}

fn sort_canon_order(canon: const CanonTable&, c_order: i64[>..]&) {
    c_order.clear();
    for i in canon.entries.len { c_order.push(i); }
    let cn = c_order.len;
    var cg: i64 = cn / 2;
    while cg > 0 {
        for i in cg..cn {
            let cur = c_order[i];
            var j: i64 = i;
            let lim = c_order.len;
            while j >= cg && j < lim {
                let prev = j - cg;
                if prev < 0 || prev >= c_order.len { break; }
                let pa = c_order[prev];
                if pa < 0 || pa >= canon.entries.len || cur < 0 || cur >= canon.entries.len { break; }
                if !slice_gt(canon.entries[pa].canon_name[..], canon.entries[cur].canon_name[..]) { break; }
                c_order[j] = pa;
                j = prev;
            }
            if j >= 0 && j < c_order.len { c_order[j] = cur; }
        }
        cg /= 2;
    }
}

fn emit_sorted_gl_field_externs(
    src:            const u8[:],
    gl_fields:      const GlobalsFieldTable&,
    used_gl_fields: const u8[:],
    order:          i64[>..]&,
    out_buf:        u8[>..]&,
) {
    order.clear();
    let ng = min(gl_fields.entries.len, used_gl_fields.len);
    for gi in ng {
        if used_gl_fields[gi] != 0 { order.push(gi); }
    }
    let n = order.len;
    let gl_n = gl_fields.entries.len;
    var gap: i64 = n / 2;
    while gap > 0 {
        for i in gap..n {
            let cur = order[i];
            var j: i64 = i;
            while j >= gap && j < n {
                let prev = j - gap;
                if prev < 0 || prev >= n { break; }
                let pa = order[prev];
                if pa < 0 || pa >= gl_n || cur < 0 || cur >= gl_n { break; }
                let pn = span_slice(src, gl_fields.entries[pa].name_span);
                let cn = span_slice(src, gl_fields.entries[cur].name_span);
                if !slice_gt(pn, cn) { break; }
                order[j] = pa;
                j = prev;
            }
            if j >= 0 && j < n { order[j] = cur; }
        }
        gap /= 2;
    }
    for gi in order {
        if gi >= 0 && gi < gl_fields.entries.len {
            let gf .= gl_fields.entries[gi];
            let ty = span_slice(src, gf.type_span);
            let nm = span_slice(src, gf.name_span);
            out_buf.append("extern ");
            out_buf.append(ty);
            if ty.len > 0 && ty[ty.len - 1] != '*' {
                out_buf.push(' ');
            }
            out_buf.append("*gs_gl_ptr_");
            out_buf.append(nm);
            out_buf.append("(void);\n");
        }
    }
}

fn has_any_used_byte(flags: const u8[:]) -> bool {
    for b in flags {
        if b != 0 { return true; }
    }
    return false;
}

fn seed_used_gl_field_types(
    src:            const u8[:],
    gl_fields:      const GlobalsFieldTable&,
    used_gl_fields: const u8[:],
    type_seeds:     u8[>..]&,
) {
    for &gf, gfi in gl_fields.entries {
        if gfi < used_gl_fields.len && used_gl_fields[gfi] != 0 {
            scan_types_in_span(src, gf.type_span, type_seeds);
        }
    }
}

fn assemble_shard_with_decls(
    src:              const u8[:],
    parsed:           const ParsedC&,
    canon:            const CanonTable&,
    spec_canon:       const SpecCanonTable&,
    gl_fields:        const GlobalsFieldTable&,
    tg:               const TypeGraph&,
    ext_idx:          const IdentIndex&,
    core_tdecl_flags: const u8[:],
    c_order:          const i64[:],
    thunk_fn_indices: const i64[:],
    hdr_rel:          const u8[:],
    is_entry_shard:   bool,
    uses_gs_gl:       bool,
    used_consts:      const u8[:],
    used_protos:      const u8[:],
    used_globals:     const u8[:],
    used_gl_fields:   const u8[:],
    used_ext:         u8[>..]&,
    type_seeds:       u8[>..]&,
    scratch_order:    i64[>..]&,
    rewritten_buf:    const u8[:],
    out_buf:          u8[>..]&,
) {
    // If a DL wrapper (`DECL_DL_CALL`) is used, also pull in its underlying `DECL_DL_PTR`.
    let ne = min(parsed.ext_items.len, used_ext.len);
    for ei in ne {
        guard ei >= 0 && ei < used_ext.len && ei < parsed.ext_items.len else { break; }
        if used_ext[ei] != 0 && parsed.ext_items[ei].kind == DECL_DL_CALL {
            mark_ext_deps_in_span(src, parsed.ext_items[ei].span, ext_idx, used_ext);
        }
    }

    // Add type seeds from selected protos, ext_items, globals, gl_fields, and optional gs_globals_block.
    if uses_gs_gl && parsed.gs_globals_block.end > parsed.gs_globals_block.start {
        scan_types_in_span(src, parsed.gs_globals_block, type_seeds);
    }
    seed_used_gl_field_types(src, gl_fields, used_gl_fields, type_seeds);
    for gi in parsed.data_items.len {
        if gi < used_globals.len && used_globals[gi] != 0 {
            scan_types_in_span(src, parsed.data_items[gi].span, type_seeds);
        }
    }
    for ei in parsed.ext_items.len {
        if ei < used_ext.len && used_ext[ei] != 0 {
            scan_types_in_span(src, parsed.ext_items[ei].span, type_seeds);
        }
    }
    for pi in parsed.protos.len {
        if pi < used_protos.len && used_protos[pi] != 0 {
            scan_types_in_span(src, parsed.protos[pi].span, type_seeds);
        }
    }
    compute_type_closure_blob(tg, src, type_seeds[..], scratch_order);

    out_buf.clear();
    out_buf.append("#include \"");
    out_buf.append(hdr_rel);
    out_buf.append("\"\n");
    if (is_entry_shard || has_any_used_byte(used_ext[..])) && parsed.includes.end > parsed.includes.start {
        out_buf.append(span_slice(src, parsed.includes));
        out_buf.push('\n');
    }

    emit_tdecl_order(src, parsed, core_tdecl_flags, scratch_order[..], out_buf);
    if uses_gs_gl && parsed.gs_globals_block.end > parsed.gs_globals_block.start {
        emit_globals_block(src, parsed.gs_globals_block, true, out_buf);
    }

    scratch_order.clear();
    for gi in parsed.data_items.len {
        if gi < used_globals.len && used_globals[gi] != 0 {
            if parsed.data_items[gi].kind == DECL_SCALAR_CONST {
                emit_data_extern_decl(src, parsed.data_items[gi], out_buf);
            } else {
                scratch_order.push(gi);
            }
        }
    }
    sort_decl_indices(src, spec_canon, parsed.data_items[..], false, scratch_order);
    for gi in scratch_order {
        if gi >= 0 && gi < parsed.data_items.len {
            emit_data_extern_decl(src, parsed.data_items[gi], out_buf);
        }
    }
    emit_sorted_gl_field_externs(src, gl_fields, used_gl_fields, scratch_order, out_buf);

    for ci in c_order {
        if ci >= 0 && ci < used_consts.len && ci < canon.entries.len && used_consts[ci] != 0 {
            emit_canon_extern_decl(src, canon.entries[ci], out_buf);
        }
    }

    emit_sorted_ext_group(src, parsed, spec_canon, used_ext[..], true, scratch_order, out_buf);
    emit_sorted_ext_group(src, parsed, spec_canon, used_ext[..], false, scratch_order, out_buf);

    scratch_order.clear();
    for pi in parsed.protos.len {
        if pi < used_protos.len && used_protos[pi] != 0 {
            scratch_order.push(pi);
        }
    }
    sort_decl_indices(src, spec_canon, parsed.protos[..], true, scratch_order);
    for pi in scratch_order {
        if pi >= 0 && pi < parsed.protos.len {
            emit_proto_rewritten(src, spec_canon, parsed.protos[pi], type_seeds, out_buf);
        }
    }

    for ti in thunk_fn_indices.len {
        let pti = parsed.protos.len + ti;
        if pti >= 0 && pti < used_protos.len && used_protos[pti] != 0 {
            let fi = thunk_fn_indices[ti];
            if fi >= 0 && fi < parsed.fns.len {
                out_buf.append("void ");
                out_buf.append(span_slice(src, parsed.fns[fi].name));
                out_buf.append("(uint8_t *p);\n");
            }
        }
    }
    out_buf.push('\n');
    out_buf.append(rewritten_buf);
}

fn push_emitted_shard(
    out:     EmitResult&,
    name:    const u8[:],
    ns:      const u8[:],
    kind:    i32,
    c_path:  const u8[:],
    content: const u8[:],
    fn_cnt:  i64,
    emit_f:  bool,
) -> bool {
    if emit_f {
        guard write_file(c_path, content) else { return false; }
    }
    var es = EmittedShard { kind: kind, c_bytes: content.len, fn_count: fn_cnt, .. };
    set_bounded(es.name, name);
    guard path_ref_set(es.ns, out.path_arena, ns) else { return false; }
    sha256_hex(content, es.content_sha256);
    guard path_ref_set(es.c_path, out.path_arena, c_path) else { return false; }
    out.shards.push(es);
    return true;
}

fn emit_split_project_with_spec(
    src:        const u8[:],
    parsed:     const ParsedC&,
    canon:      const CanonTable&,
    spec_canon: const SpecCanonTable&,
    tg:         const TypeGraph&,
    plan:       const PartitionPlan&,
    opts:       EmitOptions,
    out:        EmitResult&,
) -> bool {
    // Pack caller string slices before `reset_emit_result(out)` so `opts` cannot alias `out.path_arena`.
    var opt_buf: u8[>..] = [];
    let out_dir_end = opts.out_dir.len;
    opt_buf.append(opts.out_dir);
    let src_subdir_end = out_dir_end + opts.src_subdir.len;
    opt_buf.append(opts.src_subdir);
    let hdr_rel_end = src_subdir_end + opts.header_include_rel.len;
    opt_buf.append(opts.header_include_rel);
    let rt_out_end = hdr_rel_end + opts.common_rt_out_path.len;
    opt_buf.append(opts.common_rt_out_path);
    let opt_max_c_mb = opts.max_consts_shard_mb;
    let opt_emit_f = opts.emit_files;
    let opt_inject_exp = opts.inject_shared_exports;
    reset_emit_result(out);

    let opt_out_dir = span_slice(opt_buf[..], Span { start: 0, end: out_dir_end });
    let opt_src_subdir = span_slice(opt_buf[..], Span { start: out_dir_end, end: src_subdir_end });
    let opt_hdr_rel = span_slice(opt_buf[..], Span { start: src_subdir_end, end: hdr_rel_end });
    let opt_rt_out = span_slice(opt_buf[..], Span { start: hdr_rel_end, end: rt_out_end });

    // One reusable output staging buffer across all shards (zero 300 MB copies).
    var out_buf:       u8[>..]  = [];
    var rewritten_buf: u8[>..]  = [];
    var type_seeds:    u8[>..]  = [];
    var tdecl_order:   i64[>..] = [];
    var c_path_buf:    u8[>..]  = [];

    var core_tdecl_flags: u8[>..] = [];
    for _ in parsed.tdecls.len { core_tdecl_flags.push(0); }

    // 1. Emit `common_rt.h`.
    emit_common_rt_header(src, parsed, core_tdecl_flags, out_buf);
    sha256_hex(out_buf[..], out.common_rt_sha256);
    if opt_rt_out.len > 0 {
        c_path_buf.clear();
        c_path_buf.append(opt_rt_out);
    } else {
        emit_shard_path_str(opt_out_dir, "", "common_rt.h", c_path_buf);
    }
    guard path_ref_set(out.common_rt_path, out.path_arena, c_path_buf[..]) else { return false; }
    if opt_emit_f {
        guard write_file(c_path_buf[..], out_buf[..]) else { return false; }
    }

    var gl_fields = GlobalsFieldTable { .. };
    parse_globals_fields(src, parsed.gs_globals_block, gl_fields);

    // Build fast prototype & global lookup indices.
    // Proto table includes `parsed.protos` (0..P-1) AND `DECL_THUNK_FN` entries (P..P+T-1).
    var thunk_fn_indices: i64[>..] = [];
    for i in parsed.fns.len {
        if parsed.fns[i].kind == DECL_THUNK_FN {
            thunk_fn_indices.push(i);
        }
    }
    sort_decl_indices(src, spec_canon, parsed.fns[..], false, thunk_fn_indices);
    let total_protos = parsed.protos.len + thunk_fn_indices.len;
    var proto_idx = IdentIndex { .. };
    build_ident_index_init(proto_idx, total_protos);
    for i in parsed.protos.len {
        ident_index_put(proto_idx, src, parsed.protos[i].name, i);
    }
    for ti in thunk_fn_indices.len {
        let fi = thunk_fn_indices[ti];
        if fi >= 0 && fi < parsed.fns.len {
            ident_index_put(proto_idx, src, parsed.fns[fi].name, parsed.protos.len + ti);
        }
    }

    var global_idx = IdentIndex { .. };
    build_ident_index_init(global_idx, parsed.data_items.len);
    for i in parsed.data_items.len {
        let k = parsed.data_items[i].kind;
        if k == DECL_SCALAR_CONST || k == DECL_AGG_CONST || k == DECL_MUT_GLOBAL {
            ident_index_put(global_idx, src, parsed.data_items[i].name, i);
        }
    }

    var ext_idx = IdentIndex { .. };
    build_ident_index_init(ext_idx, parsed.ext_items.len);
    for i in parsed.ext_items.len {
        if parsed.ext_items[i].kind != DECL_DL_TABLE {
            ident_index_put(ext_idx, src, parsed.ext_items[i].name, i);
        }
    }

    var used_consts:    u8[>..] = [];
    var used_protos:    u8[>..] = [];
    var used_globals:   u8[>..] = [];
    var used_gl_fields: u8[>..] = [];
    var used_ext:       u8[>..] = [];
    for _ in canon.entries.len { used_consts.push(0); }
    for _ in total_protos { used_protos.push(0); }
    for _ in parsed.data_items.len { used_globals.push(0); }
    for _ in gl_fields.entries.len { used_gl_fields.push(0); }
    for _ in parsed.ext_items.len { used_ext.push(0); }

    // 2. Emit `gs_runtime.c` when standalone/shared.
    if parsed.is_standalone {
        out_buf.clear();
        out_buf.append("#define GS_SEPARATE_RUNTIME 1\n#define GS_RUNTIME_OBJECT 1\n");
        let pre_end = if parsed.rt_impl.start > parsed.preamble.start { parsed.rt_impl.start } else { parsed.preamble.end };
        // Copy preamble up to runtime.h (preserving -D defines and GS_NEED_THREADS, stripping GS_DEBUG).
        var pre_rem = span_slice(src, Span { start: parsed.preamble.start, end: pre_end });
        while pre_rem.len > 0 {
            let line, rest = take_next_line(pre_rem);
            pre_rem = rest;
            let lt = trim_ascii(line);
            if starts_with(lt, "#define GS_DEBUG ") || lt == "#define GS_DEBUG" { continue; }
            out_buf.append(line);
            out_buf.push('\n');
        }
        if parsed.rt_impl.end > parsed.rt_impl.start {
            out_buf.push('\n');
            out_buf.append(span_slice(src, parsed.rt_impl));
            out_buf.push('\n');
        }
        if parsed.rt_threads.end > parsed.rt_threads.start {
            out_buf.push('\n');
            out_buf.append(span_slice(src, parsed.rt_threads));
            out_buf.push('\n');
        }
        if parsed.runtime_ext.end > parsed.runtime_ext.start {
            out_buf.push('\n');
            out_buf.append(span_slice(src, parsed.runtime_ext));
            out_buf.push('\n');
        }
        if parsed.rt_os.end > parsed.rt_os.start {
            out_buf.push('\n');
            out_buf.append(span_slice(src, parsed.rt_os));
            out_buf.push('\n');
        }
        if parsed.includes.end > parsed.includes.start {
            out_buf.push('\n');
            out_buf.append(span_slice(src, parsed.includes));
            out_buf.push('\n');
        }
        emit_shard_path_str(opt_out_dir, opt_src_subdir, "gs_runtime.c", c_path_buf);
        guard push_emitted_shard(out, "gs_runtime", "_runtime", SHARD_RUNTIME, c_path_buf[..], out_buf[..], 0, opt_emit_f) else {
            return false;
        }
    }

    // Sort canonical entry indices by canon_name once for deterministic emission across all shards.
    var c_order: i64[>..] = [];
    sort_canon_order(canon, c_order);

    // 3. Emit `gs_consts_*.c` (sub-sharded by byte budget if > max_consts_shard_mb).
    if canon.entries.len > 0 {
        var total_cb: i64 = 0;
        for &ce in canon.entries { total_cb += ce.byte_size; }
        let c_lim = (if opt_max_c_mb > 0 { opt_max_c_mb } else { 4 }) * 1024 * 1024;
        var k_c: i64 = 1;
        if total_cb > c_lim {
            k_c = next_pow2((total_cb + c_lim - 1) / c_lim);
        }

        for b in k_c {
            out_buf.clear();
            out_buf.append("#include \"");
            out_buf.append(opt_hdr_rel);
            out_buf.append("\"\n");

            var count_in_b: i64 = 0;
            // First emit extern declarations for any `gs_kf_*` referenced by a `DECL_GS_LOC` in this bucket that lives in another bucket.
            for oi in c_order.len {
                let ci = c_order[oi];
                if ci < 0 || ci >= canon.entries.len { continue; }
                let ce .= canon.entries[ci];
                let cb = if k_c > 1 { (fnv1a_64(ce.canon_name[..]) & ((k_c - 1) as u64)) as i64 } else { 0 };
                if cb != b { continue; }
                count_in_b++;
                if ce.kind == DECL_GS_LOC && ce.resolved_file_canon.len > 0 {
                    let fb = if k_c > 1 { (fnv1a_64(ce.resolved_file_canon[..]) & ((k_c - 1) as u64)) as i64 } else { 0 };
                    if fb != b {
                        out_buf.append("extern const char ");
                        out_buf.append(ce.resolved_file_canon[..]);
                        out_buf.append("[];\n");
                    }
                }
            }
            if count_in_b == 0 { continue; }

            // Emit `DECL_GS_FILE` first so local `DECL_GS_LOC` sees them.
            for ci in c_order {
                if ci < 0 || ci >= canon.entries.len { continue; }
                let ce .= canon.entries[ci];
                let cb = if k_c > 1 { (fnv1a_64(ce.canon_name[..]) & ((k_c - 1) as u64)) as i64 } else { 0 };
                if cb == b && ce.kind == DECL_GS_FILE {
                    emit_canon_def(src, ce, out_buf);
                }
            }
            for ci in c_order {
                if ci < 0 || ci >= canon.entries.len { continue; }
                let ce .= canon.entries[ci];
                let cb = if k_c > 1 { (fnv1a_64(ce.canon_name[..]) & ((k_c - 1) as u64)) as i64 } else { 0 };
                if cb == b && ce.kind != DECL_GS_FILE {
                    emit_canon_def(src, ce, out_buf);
                }
            }

            var sname: u8[..96] = [];
            set_bounded(sname, "gs_consts_");
            append_2digit(sname, b);
            var fname: u8[..104] = [];
            set_bounded(fname, sname[..]);
            fname.append(".c");
            emit_shard_path_str(opt_out_dir, opt_src_subdir, fname[..], c_path_buf);
            guard push_emitted_shard(out, sname[..], "_consts", SHARD_CONSTS, c_path_buf[..], out_buf[..], 0, opt_emit_f) else {
                return false;
            }
        }
    }

    // 4. Emit `gs_data.c` (single definitions of TLS runtime vars, gs_globals_main, mutable/agg globals, gs_dl* slots).
    out_buf.clear();
    type_seeds.clear();
    for i in used_consts.len { used_consts[i] = 0; }
    if parsed.gs_globals_block.end > parsed.gs_globals_block.start {
        scan_types_in_span(src, parsed.gs_globals_block, type_seeds);
    }
    for &d in parsed.data_items {
        if d.kind == DECL_MUT_GLOBAL || d.kind == DECL_AGG_CONST {
            scan_types_in_span(src, d.span, type_seeds);
        }
    }
    for &ei in parsed.ext_items {
        if ei.kind == DECL_DL_PTR {
            scan_types_in_span(src, ei.span, type_seeds);
        }
    }
    compute_type_closure_blob(tg, src, type_seeds[..], tdecl_order);

    out_buf.append("#include \"");
    out_buf.append(opt_hdr_rel);
    out_buf.append("\"\n");
    if parsed.includes.end > parsed.includes.start {
        out_buf.append(span_slice(src, parsed.includes));
        out_buf.push('\n');
    }
    emit_tdecl_order(src, parsed, core_tdecl_flags[..], tdecl_order[..], out_buf);
    out_buf.append("GS_TLS gs_stack *gs_stks;\nGS_TLS int64_t gs_nstks;\nGS_TLS void *gs_gl;\n");
    if parsed.gs_globals_block.end > parsed.gs_globals_block.start {
        emit_globals_block(src, parsed.gs_globals_block, false, out_buf);
        emit_globals_accessors(src, gl_fields, out_buf);
    }
    for &d in parsed.data_items {
        if d.kind == DECL_MUT_GLOBAL || d.kind == DECL_AGG_CONST {
            emit_data_def_rewritten(src, spec_canon, d.span, type_seeds, out_buf);
        }
    }
    for &ei in parsed.ext_items {
        if ei.kind == DECL_DL_PTR {
            emit_strip_static_and_inline(span_slice(src, ei.span), false, out_buf);
            out_buf.push('\n');
        }
    }
    emit_shard_path_str(opt_out_dir, opt_src_subdir, "gs_data.c", c_path_buf);
    guard push_emitted_shard(out, "gs_data", "_data", SHARD_DATA, c_path_buf[..], out_buf[..], 0, opt_emit_f) else {
        return false;
    }

    // 5. Emit each code shard from `plan.shards`.
    for &sp in plan.shards {
        tdecl_order.clear();
        let f_start = max(0, sp.fn_indices_start);
        let f_end = min(f_start + sp.fn_indices_len, plan.fn_indices.len);
        for k in f_start..f_end {
            tdecl_order.push(plan.fn_indices[k]);
        }
        let fn_cnt = tdecl_order.len;
        // Sort functions in shard by canonical `<cname>` for deterministic hashing.
        sort_decl_indices(src, spec_canon, parsed.fns[..], true, tdecl_order);

        for i in used_consts.len { used_consts[i] = 0; }
        for i in used_protos.len { used_protos[i] = 0; }
        for i in used_globals.len { used_globals[i] = 0; }
        for i in used_gl_fields.len { used_gl_fields[i] = 0; }
        for i in used_ext.len { used_ext[i] = 0; }
        var uses_gs_gl = false;
        type_seeds.clear();
        rewritten_buf.clear();

        // First scan and build rewritten function bodies into `rewritten_buf` (reusing `out_buf` as per-fn scratch).
        for fi in tdecl_order {
            if fi < 0 || fi >= parsed.fns.len { continue; }
            let f .= parsed.fns[fi];
            if f.line_dir.end > f.line_dir.start {
                rewritten_buf.append(span_slice(src, f.line_dir));
                rewritten_buf.push('\n');
            }
            out_buf.clear();
            scan_and_rewrite_span(
                src, f.span, canon, spec_canon, gl_fields, proto_idx, global_idx, ext_idx,
                used_consts, used_protos, used_globals, used_ext, used_gl_fields,
                uses_gs_gl, true, type_seeds, out_buf, true,
            );
            emit_fn_unit_header_rewritten(out_buf[..], f, false, false, rewritten_buf);
            rewritten_buf.append("\n\n");
        }

        assemble_shard_with_decls(
            src, parsed, canon, spec_canon, gl_fields, tg, ext_idx, core_tdecl_flags[..], c_order[..],
            thunk_fn_indices[..], opt_hdr_rel, false, uses_gs_gl, used_consts[..], used_protos[..],
            used_globals[..], used_gl_fields[..], used_ext, type_seeds, tdecl_order, rewritten_buf[..], out_buf,
        );

        var fname: u8[..104] = [];
        set_bounded(fname, sp.name[..]);
        fname.append(".c");
        emit_shard_path_str(opt_out_dir, opt_src_subdir, fname[..], c_path_buf);
        guard push_emitted_shard(out, sp.name[..], shard_plan_ns(plan, sp), SHARD_CODE, c_path_buf[..], out_buf[..], fn_cnt, opt_emit_f) else {
            return false;
        }
    }

    // 6. Emit `gs_entry.c` (gs_dllibs/gs_dlbinds, gs_init_globals, gs_tmain_*, gs_program_init, goose_init/exit, exports, main).
    for i in used_consts.len { used_consts[i] = 0; }
    for i in used_protos.len { used_protos[i] = 0; }
    for i in used_globals.len { used_globals[i] = 0; }
    for i in used_gl_fields.len { used_gl_fields[i] = 0; }
    for i in used_ext.len { used_ext[i] = 0; }
    var entry_uses_gl = parsed.gs_globals_block.end > parsed.gs_globals_block.start;
    type_seeds.clear();
    rewritten_buf.clear();

    var entry_fn_cnt: i64 = 0;
    for &ei in parsed.ext_items {
        if ei.kind == DECL_DL_TABLE {
            mark_ext_deps_in_span(src, ei.span, ext_idx, used_ext);
            rewritten_buf.append(span_slice(src, ei.span));
            rewritten_buf.push('\n');
        }
    }
    for i in parsed.fns.len {
        let f .= parsed.fns[i];
        if f.kind != DECL_ENTRY_FN && f.kind != DECL_THUNK_FN { continue; }
        entry_fn_cnt++;
        if f.line_dir.end > f.line_dir.start {
            rewritten_buf.append(span_slice(src, f.line_dir));
            rewritten_buf.push('\n');
        }
        out_buf.clear();
        scan_and_rewrite_span(
            src, f.span, canon, spec_canon, gl_fields, proto_idx, global_idx, ext_idx,
            used_consts, used_protos, used_globals, used_ext, used_gl_fields,
            entry_uses_gl, false, type_seeds, out_buf, true,
        );
        emit_fn_unit_header_rewritten(out_buf[..], f, true, opt_inject_exp, rewritten_buf);
        rewritten_buf.append("\n\n");
    }

    assemble_shard_with_decls(
        src, parsed, canon, spec_canon, gl_fields, tg, ext_idx, core_tdecl_flags[..], c_order[..],
        thunk_fn_indices[..], opt_hdr_rel, true, entry_uses_gl, used_consts[..], used_protos[..],
        used_globals[..], used_gl_fields[..], used_ext, type_seeds, tdecl_order, rewritten_buf[..], out_buf,
    );

    emit_shard_path_str(opt_out_dir, opt_src_subdir, "gs_entry.c", c_path_buf);
    guard push_emitted_shard(out, "gs_entry", "_entry", SHARD_ENTRY, c_path_buf[..], out_buf[..], entry_fn_cnt, opt_emit_f) else {
        return false;
    }

    build_spec_families_json(src, parsed, out.spec_families_json);
    return true;
}

fn emit_split_project(
    src:    const u8[:],
    parsed: const ParsedC&,
    canon:  const CanonTable&,
    tg:     const TypeGraph&,
    plan:   const PartitionPlan&,
    opts:   EmitOptions,
    out:    EmitResult&,
) -> bool {
    var spec_canon = SpecCanonTable { .. };
    build_spec_canon_table(src, parsed, canon, spec_canon);
    return emit_split_project_with_spec(src, parsed, canon, spec_canon, tg, plan, opts, out);
}
