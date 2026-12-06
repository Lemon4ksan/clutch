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
        let ei = idx.buckets[slot];
        if ei < 0 {
            let ni = idx.entries.len;
            idx.entries.push(IdentMapEntry { name: name_sp, idx: val, hash: h });
            idx.buckets[slot] = ni;
            return;
        }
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
        let ei = idx.buckets[slot];
        if ei < 0 { return -1; }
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

// Rewrites `#define GS_DEBUG ...` out and rewrites `static GS_TLS gs_stks/gs_nstks/gs_gl;` to `extern GS_TLS`.
fn emit_rewritten_preamble(src: const u8[:], preamble_sp: Span, is_standalone: bool, out: u8[>..]&) {
    let text = span_slice(src, preamble_sp);
    var injected_sep = !is_standalone;
    var rem = text;
    while rem.len > 0 {
        let line, rest = take_next_line(rem);
        rem = rest;
        let t = trim_ascii(line);
        // Strip `#define GS_DEBUG ...` so per-shard `-DGS_DEBUG=1` controls debug builds cleanly.
        if starts_with(t, "#define GS_DEBUG ") || t == "#define GS_DEBUG" {
            continue;
        }
        if !injected_sep && t.len >= 17 && t[0] == '/' && t[1] == '*' && starts_with(t[2..], " Goose runtime:") {
            out.append("#define GS_SEPARATE_RUNTIME 1\n");
            injected_sep = true;
        }
        if t == "static GS_TLS gs_stack *gs_stks;" {
            out.append("extern GS_TLS gs_stack *gs_stks;\n");
            continue;
        }
        if t == "static GS_TLS int64_t gs_nstks;" {
            out.append("extern GS_TLS int64_t gs_nstks;\n");
            continue;
        }
        if t == "static GS_TLS void *gs_gl;" {
            out.append("extern GS_TLS void *gs_gl;\n");
            continue;
        }
        out.append(line);
        out.push('\n');
    }
}

fn emit_strip_static_and_inline(text: const u8[:], strip_inline: bool, out: u8[>..]&) {
    var cur = text;
    // Preserve leading whitespace/newlines.
    while cur.len > 0 && is_ascii_space(cur[0]) {
        out.push(cur[0]);
        cur = cur[1..];
    }
    if starts_with(cur, "static ") {
        cur = cur[7..];
        while cur.len > 0 && is_horiz_space(cur[0]) { cur = cur[1..]; }
    }
    if strip_inline && starts_with(cur, "GS_INLINE ") {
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
        if eq > 0 {
            var lhs = trim_ascii(full[..eq]);
            if starts_with(lhs, "static ") { lhs = trim_ascii(lhs[7..]); }
            out.append("extern ");
            out.append(lhs);
            out.append(";\n");
            return;
        }
    }
    var cur = trim_ascii(full);
    if starts_with(cur, "static ") {
        cur = trim_ascii(cur[7..]);
    }
    let eq = find_decl_eq_outside_str(cur);
    if eq > 0 {
        cur = trim_ascii(cur[..eq]);
    }
    out.append("extern ");
    out.append(cur);
    if cur.len == 0 || cur[cur.len - 1] != ';' {
        out.push(';');
    }
    out.push('\n');
}

fn emit_globals_block_extern(src: const u8[:], gb_sp: Span, out: u8[>..]&) {
    let text = span_slice(src, gb_sp);
    var rem = text;
    while rem.len > 0 {
        let line, rest = take_next_line(rem);
        rem = rest;
        let t = trim_ascii(line);
        if starts_with(t, "static gs_globals_t ") {
            out.append("extern ");
            out.append(t[7..]);
            out.push('\n');
        } else {
            out.append(line);
            out.push('\n');
        }
    }
}

fn emit_globals_block_def(src: const u8[:], gb_sp: Span, out: u8[>..]&) {
    let text = span_slice(src, gb_sp);
    var rem = text;
    while rem.len > 0 {
        let line, rest = take_next_line(rem);
        rem = rest;
        let t = trim_ascii(line);
        if starts_with(t, "static gs_globals_t ") {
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
    var any_core = false;
    for i in parsed.tdecls.len {
        let nm = span_slice(src, parsed.tdecls[i].name);
        if is_core_rt_tdecl_name(nm) {
            core_flags[i] = 1;
            any_core = true;
        }
    }
    if any_core {
        out_buf.append("\n#pragma pack(push, 1)\n");
        for i in parsed.tdecls.len {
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
    if parsed.includes.end > parsed.includes.start {
        out_buf.push('\n');
        out_buf.append(span_slice(src, parsed.includes));
        out_buf.push('\n');
    }
}

fn emit_ext_item_decl(src: const u8[:], ei: const DeclItem&, out: u8[>..]&) {
    let full = span_slice(src, ei.span);
    if ei.kind == DECL_DL_PTR {
        var cur = trim_ascii(full);
        if starts_with(cur, "static ") { cur = trim_ascii(cur[7..]); }
        out.append("extern ");
        out.append(cur);
        out.push('\n');
    } else if ei.kind == DECL_DL_CALL {
        var cur = trim_ascii(full);
        if starts_with(cur, "static ") { cur = trim_ascii(cur[7..]); }
        out.append("static inline ");
        out.append(cur);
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
        if ei >= 0 {
            used_ext[ei] = 1;
        }
    }
}

fn emit_shard_path_str(out_dir: const u8[:], src_subdir: const u8[:], filename: const u8[:], out: u8[>..]&) {
    out.clear();
    if out_dir.len > 0 {
        out.append(out_dir);
        if out[out.len - 1] != '/' && out[out.len - 1] != '\\' {
            out.push('/');
        }
    }
    if src_subdir.len > 0 {
        out.append(src_subdir);
        if out[out.len - 1] != '/' && out[out.len - 1] != '\\' {
            out.push('/');
        }
    }
    out.append(filename);
}

// Rewrites identifiers inside `body_span` (skipping strings/comments) for canonical constants
// while recording used consts, protos, globals, `GS_GL`, and type-seed identifiers.
fn scan_and_rewrite_span(
    src:           const u8[:],
    sp:            Span,
    canon:         const CanonTable&,
    proto_idx:     const IdentIndex&,
    global_idx:    const IdentIndex&,
    ext_idx:       const IdentIndex&,
    used_consts:   u8[>..]&,
    used_protos:   u8[>..]&,
    used_globals:  u8[>..]&,
    used_ext:      u8[>..]&,
    uses_gs_gl:    bool&,
    type_seeds:    u8[>..]&,
    out_rewritten: u8[>..]&,
    write_body:    bool,
) {
    var pos = sp.start;
    let lim = sp.end;
    var last_copy = pos;
    while pos < lim {
        let id_sp = next_c_ident(src, pos, lim);
        if id_sp.end <= id_sp.start { break; }
        let id = span_slice(src, id_sp);

        if id == "GS_GL" || id == "gs_globals_main" {
            uses_gs_gl = true;
        }
        let ci = lookup_canon(canon, src, id);
        if ci >= 0 {
            used_consts[ci] = 1;
            if write_body {
                if id_sp.start > last_copy {
                    out_rewritten.append(src[last_copy..id_sp.start]);
                }
                out_rewritten.append(canon.entries[ci].canon_name[..]);
                last_copy = id_sp.end;
            }
            continue;
        }
        let pi = ident_index_get(proto_idx, src, id);
        if pi >= 0 {
            used_protos[pi] = 1;
            continue;
        }
        let gi = ident_index_get(global_idx, src, id);
        if gi >= 0 {
            used_globals[gi] = 1;
            continue;
        }
        let ei = ident_index_get(ext_idx, src, id);
        if ei >= 0 {
            used_ext[ei] = 1;
            continue;
        }
        if !is_c_type_keyword(id) {
            type_seeds.append(id);
            type_seeds.push('\n');
        }
    }
    if write_body && last_copy < lim {
        out_rewritten.append(src[last_copy..lim]);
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
        var pos:        i64 = 0;
        while pos < rewritten.len {
            let nl = index_of_byte(rewritten[pos..], '\n');
            let le = if nl >= 0 { pos + nl } else { rewritten.len };
            let lt = trim_ascii(rewritten[pos..le]);
            if starts_with(lt, "#endif") {
                // Only treat `#endif` at brace depth 0 (col 0) before the dispatcher.
                if pos == 0 || rewritten[pos] == '#' {
                    let after = if le < rewritten.len { le + 1 } else { le };
                    let rest_t = trim_ascii(rewritten[after..]);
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
            let blim = min(bname.len, st.base_name.cap);
            st.base_name.append(bname[..blim]);
            let nlim = min(ns.len, st.ns.cap);
            st.ns.append(ns[..nlim]);
            fams.push(st);
        }
    }

    // Sort by c_bytes descending (shell sort).
    var gap: i64 = fams.len / 2;
    while gap > 0 {
        var i: i64 = gap;
        while i < fams.len {
            let cur = fams[i];
            var j: i64 = i;
            while j >= gap && fams[j - gap].c_bytes < cur.c_bytes {
                fams[j] = fams[j - gap];
                j -= gap;
            }
            fams[j] = cur;
            i++;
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
    var sha: u8[>..] = [];
    sha256_hex(content, sha);
    if emit_f {
        guard write_file(c_path, content) else { return false; }
    }
    var es = EmittedShard { kind: kind, c_bytes: content.len, fn_count: fn_cnt, .. };
    set_bounded(es.name, name);
    guard path_ref_set(es.ns, out.path_arena, ns) else { return false; }
    set_bounded(es.content_sha256, sha[..]);
    guard path_ref_set(es.c_path, out.path_arena, c_path) else { return false; }
    out.shards.push(es);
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
    var opt_out_dir: u8[>..] = [];
    opt_out_dir.append(opts.out_dir);
    var opt_src_subdir: u8[>..] = [];
    opt_src_subdir.append(opts.src_subdir);
    var opt_hdr_rel: u8[>..] = [];
    opt_hdr_rel.append(opts.header_include_rel);
    var opt_rt_out: u8[>..] = [];
    opt_rt_out.append(opts.common_rt_out_path);
    let opt_max_c_mb = opts.max_consts_shard_mb;
    let opt_emit_f = opts.emit_files;
    let opt_inject_exp = opts.inject_shared_exports;
    reset_emit_result(out);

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
    var rt_sha: u8[>..] = [];
    sha256_hex(out_buf[..], rt_sha);
    set_bounded(out.common_rt_sha256, rt_sha[..]);
    if opt_rt_out[..].len > 0 {
        c_path_buf.clear();
        c_path_buf.append(opt_rt_out[..]);
    } else {
        c_path_buf.clear();
        if opt_out_dir[..].len > 0 {
            c_path_buf.append(opt_out_dir[..]);
            if c_path_buf[c_path_buf.len - 1] != '/' && c_path_buf[c_path_buf.len - 1] != '\\' {
                c_path_buf.push('/');
            }
        }
        c_path_buf.append("common_rt.h");
    }
    guard path_ref_set(out.common_rt_path, out.path_arena, c_path_buf[..]) else { return false; }
    if opt_emit_f {
        guard write_file(c_path_buf[..], out_buf[..]) else { return false; }
    }

    // Build fast prototype & global lookup indices.
    // Proto table includes `parsed.protos` (0..P-1) AND `DECL_THUNK_FN` entries (P..P+T-1).
    var thunk_fn_indices: i64[>..] = [];
    for i in parsed.fns.len {
        if parsed.fns[i].kind == DECL_THUNK_FN {
            thunk_fn_indices.push(i);
        }
    }
    let total_protos = parsed.protos.len + thunk_fn_indices.len;
    var proto_idx = IdentIndex { .. };
    build_ident_index_init(proto_idx, total_protos);
    for i in parsed.protos.len {
        ident_index_put(proto_idx, src, parsed.protos[i].name, i);
    }
    for ti in thunk_fn_indices.len {
        let fi = thunk_fn_indices[ti];
        ident_index_put(proto_idx, src, parsed.fns[fi].name, parsed.protos.len + ti);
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

    var used_consts:  u8[>..] = [];
    var used_protos:  u8[>..] = [];
    var used_globals: u8[>..] = [];
    var used_ext:     u8[>..] = [];
    for _ in canon.entries.len { used_consts.push(0); }
    for _ in total_protos { used_protos.push(0); }
    for _ in parsed.data_items.len { used_globals.push(0); }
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
        emit_shard_path_str(opt_out_dir[..], opt_src_subdir[..], "gs_runtime.c", c_path_buf);
        guard push_emitted_shard(out, "gs_runtime", "_runtime", SHARD_RUNTIME, c_path_buf[..], out_buf[..], 0, opt_emit_f) else {
            return false;
        }
    }

    // 3. Emit `gs_consts_*.c` (sub-sharded by byte budget if > max_consts_shard_mb).
    if canon.entries.len > 0 {
        var total_cb: i64 = 0;
        for &ce in canon.entries { total_cb += ce.byte_size; }
        let c_lim = (if opt_max_c_mb > 0 { opt_max_c_mb } else { 4 }) * 1024 * 1024;
        var k_c: i64 = 1;
        if total_cb > c_lim {
            k_c = next_pow2((total_cb + c_lim - 1) / c_lim);
        }
        // Sort canonical entry indices by canon_name for deterministic emission.
        var c_order: i64[>..] = [];
        for i in canon.entries.len { c_order.push(i); }
        var cg: i64 = c_order.len / 2;
        while cg > 0 {
            var i: i64 = cg;
            while i < c_order.len {
                let cur = c_order[i];
                var j: i64 = i;
                while j >= cg && slice_gt(canon.entries[c_order[j - cg]].canon_name[..], canon.entries[cur].canon_name[..]) {
                    c_order[j] = c_order[j - cg];
                    j -= cg;
                }
                c_order[j] = cur;
                i++;
            }
            cg /= 2;
        }

        for b in k_c {
            out_buf.clear();
            out_buf.append("#include \"");
            out_buf.append(opt_hdr_rel[..]);
            out_buf.append("\"\n");

            var count_in_b: i64 = 0;
            // First emit extern declarations for any `gs_kf_*` referenced by a `DECL_GS_LOC` in this bucket that lives in another bucket.
            for oi in c_order.len {
                let ci = c_order[oi];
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
            for oi in c_order.len {
                let ci = c_order[oi];
                let ce .= canon.entries[ci];
                let cb = if k_c > 1 { (fnv1a_64(ce.canon_name[..]) & ((k_c - 1) as u64)) as i64 } else { 0 };
                if cb == b && ce.kind == DECL_GS_FILE {
                    emit_canon_def(src, ce, out_buf);
                }
            }
            for oi in c_order.len {
                let ci = c_order[oi];
                let ce .= canon.entries[ci];
                let cb = if k_c > 1 { (fnv1a_64(ce.canon_name[..]) & ((k_c - 1) as u64)) as i64 } else { 0 };
                if cb == b && ce.kind != DECL_GS_FILE {
                    emit_canon_def(src, ce, out_buf);
                }
            }

            var sname: u8[..96] = [];
            set_bounded(sname, "gs_consts_");
            append_2digit(sname, b);
            var fname: u8[>..] = [];
            fname.append(sname[..]);
            fname.append(".c");
            emit_shard_path_str(opt_out_dir[..], opt_src_subdir[..], fname[..], c_path_buf);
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
    out_buf.append(opt_hdr_rel[..]);
    out_buf.append("\"\n");
    if tdecl_order.len > 0 {
        out_buf.append("#pragma pack(push, 1)\n");
        for ti in tdecl_order {
            if core_tdecl_flags[ti] == 0 {
                out_buf.append(span_slice(src, parsed.tdecls[ti].span));
                out_buf.push('\n');
            }
        }
        out_buf.append("#pragma pack(pop)\n");
    }
    out_buf.append("GS_TLS gs_stack *gs_stks;\nGS_TLS int64_t gs_nstks;\nGS_TLS void *gs_gl;\n");
    if parsed.gs_globals_block.end > parsed.gs_globals_block.start {
        emit_globals_block_def(src, parsed.gs_globals_block, out_buf);
    }
    for &d in parsed.data_items {
        if d.kind == DECL_MUT_GLOBAL || d.kind == DECL_AGG_CONST {
            emit_strip_static_and_inline(span_slice(src, d.span), false, out_buf);
            out_buf.push('\n');
        }
    }
    for &ei in parsed.ext_items {
        if ei.kind == DECL_DL_PTR {
            emit_strip_static_and_inline(span_slice(src, ei.span), false, out_buf);
            out_buf.push('\n');
        }
    }
    emit_shard_path_str(opt_out_dir[..], opt_src_subdir[..], "gs_data.c", c_path_buf);
    guard push_emitted_shard(out, "gs_data", "_data", SHARD_DATA, c_path_buf[..], out_buf[..], 0, opt_emit_f) else {
        return false;
    }

    // 5. Emit each code shard from `plan.shards`.
    var sorted_fns: i64[>..] = [];
    for si in plan.shards.len {
        let sp .= plan.shards[si];
        sorted_fns.clear();
        for k in sp.fn_indices_start..sp.fn_indices_start + sp.fn_indices_len {
            sorted_fns.push(plan.fn_indices[k]);
        }
        // Sort functions in shard by `<cname>` for deterministic hashing.
        var fg: i64 = sorted_fns.len / 2;
        while fg > 0 {
            var i: i64 = fg;
            while i < sorted_fns.len {
                let cur = sorted_fns[i];
                let cur_n = span_slice(src, parsed.fns[cur].name);
                var j: i64 = i;
                while j >= fg && slice_gt(span_slice(src, parsed.fns[sorted_fns[j - fg]].name), cur_n) {
                    sorted_fns[j] = sorted_fns[j - fg];
                    j -= fg;
                }
                sorted_fns[j] = cur;
                i++;
            }
            fg /= 2;
        }

        for i in used_consts.len { used_consts[i] = 0; }
        for i in used_protos.len { used_protos[i] = 0; }
        for i in used_globals.len { used_globals[i] = 0; }
        for i in used_ext.len { used_ext[i] = 0; }
        var uses_gs_gl = false;
        type_seeds.clear();
        rewritten_buf.clear();

        // First scan and build rewritten function bodies into `rewritten_buf`.
        for fi in sorted_fns {
            let f .= parsed.fns[fi];
            if f.line_dir.end > f.line_dir.start {
                rewritten_buf.append(span_slice(src, f.line_dir));
                rewritten_buf.push('\n');
            }
            var one_fn: u8[>..] = [];
            scan_and_rewrite_span(
                src, f.span, canon, proto_idx, global_idx, ext_idx,
                used_consts, used_protos, used_globals, used_ext, uses_gs_gl,
                type_seeds, one_fn, true,
            );
            emit_fn_unit_header_rewritten(one_fn[..], f, false, false, rewritten_buf);
            rewritten_buf.append("\n\n");
        }

        // If a DL wrapper (`DECL_DL_CALL`) is used, also pull in its underlying `DECL_DL_PTR`.
        for ei in parsed.ext_items.len {
            if used_ext[ei] != 0 && parsed.ext_items[ei].kind == DECL_DL_CALL {
                mark_ext_deps_in_span(src, parsed.ext_items[ei].span, ext_idx, used_ext);
            }
        }

        // Add type seeds from selected protos, ext_items, globals, and optional gs_globals_block.
        if uses_gs_gl && parsed.gs_globals_block.end > parsed.gs_globals_block.start {
            scan_types_in_span(src, parsed.gs_globals_block, type_seeds);
        }
        for gi in parsed.data_items.len {
            if used_globals[gi] != 0 {
                scan_types_in_span(src, parsed.data_items[gi].span, type_seeds);
            }
        }
        for ei in parsed.ext_items.len {
            if used_ext[ei] != 0 {
                scan_types_in_span(src, parsed.ext_items[ei].span, type_seeds);
            }
        }
        for pi in parsed.protos.len {
            if used_protos[pi] != 0 {
                scan_types_in_span(src, parsed.protos[pi].span, type_seeds);
            }
        }
        compute_type_closure_blob(tg, src, type_seeds[..], tdecl_order);

        out_buf.clear();
        out_buf.append("#include \"");
        out_buf.append(opt_hdr_rel[..]);
        out_buf.append("\"\n");

        if tdecl_order.len > 0 {
            out_buf.append("#pragma pack(push, 1)\n");
            for ti in tdecl_order {
                if core_tdecl_flags[ti] == 0 {
                    out_buf.append(span_slice(src, parsed.tdecls[ti].span));
                    out_buf.push('\n');
                }
            }
            out_buf.append("#pragma pack(pop)\n");
        }
        if uses_gs_gl && parsed.gs_globals_block.end > parsed.gs_globals_block.start {
            emit_globals_block_extern(src, parsed.gs_globals_block, out_buf);
        }
        for gi in parsed.data_items.len {
            if used_globals[gi] != 0 {
                emit_data_extern_decl(src, parsed.data_items[gi], out_buf);
            }
        }
        for ci in canon.entries.len {
            if used_consts[ci] != 0 {
                emit_canon_extern_decl(src, canon.entries[ci], out_buf);
            }
        }
        for ei in parsed.ext_items.len {
            if used_ext[ei] != 0 && parsed.ext_items[ei].kind == DECL_DL_PTR {
                emit_ext_item_decl(src, parsed.ext_items[ei], out_buf);
            }
        }
        for ei in parsed.ext_items.len {
            if used_ext[ei] != 0 && parsed.ext_items[ei].kind != DECL_DL_PTR {
                emit_ext_item_decl(src, parsed.ext_items[ei], out_buf);
            }
        }
        for pi in parsed.protos.len {
            if used_protos[pi] != 0 {
                emit_strip_static_and_inline(span_slice(src, parsed.protos[pi].span), true, out_buf);
                out_buf.push('\n');
            }
        }
        for ti in thunk_fn_indices.len {
            if used_protos[parsed.protos.len + ti] != 0 {
                let fi = thunk_fn_indices[ti];
                out_buf.append("void ");
                out_buf.append(span_slice(src, parsed.fns[fi].name));
                out_buf.append("(uint8_t *p);\n");
            }
        }
        out_buf.push('\n');
        out_buf.append(rewritten_buf[..]);

        var fname: u8[>..] = [];
        fname.append(sp.name[..]);
        fname.append(".c");
        emit_shard_path_str(opt_out_dir[..], opt_src_subdir[..], fname[..], c_path_buf);
        guard push_emitted_shard(out, sp.name[..], shard_plan_ns(plan, sp), SHARD_CODE, c_path_buf[..], out_buf[..], sorted_fns.len, opt_emit_f) else {
            return false;
        }
    }

    // 6. Emit `gs_entry.c` (gs_dllibs/gs_dlbinds, gs_init_globals, gs_tmain_*, gs_program_init, goose_init/exit, exports, main).
    for i in used_consts.len { used_consts[i] = 0; }
    for i in used_protos.len { used_protos[i] = 0; }
    for i in used_globals.len { used_globals[i] = 0; }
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
        var one_fn: u8[>..] = [];
        scan_and_rewrite_span(
            src, f.span, canon, proto_idx, global_idx, ext_idx,
            used_consts, used_protos, used_globals, used_ext, entry_uses_gl,
            type_seeds, one_fn, true,
        );
        emit_fn_unit_header_rewritten(one_fn[..], f, true, opt_inject_exp, rewritten_buf);
        rewritten_buf.append("\n\n");
    }

    for ei in parsed.ext_items.len {
        if used_ext[ei] != 0 && parsed.ext_items[ei].kind == DECL_DL_CALL {
            mark_ext_deps_in_span(src, parsed.ext_items[ei].span, ext_idx, used_ext);
        }
    }

    if entry_uses_gl && parsed.gs_globals_block.end > parsed.gs_globals_block.start {
        scan_types_in_span(src, parsed.gs_globals_block, type_seeds);
    }
    for gi in parsed.data_items.len {
        if used_globals[gi] != 0 {
            scan_types_in_span(src, parsed.data_items[gi].span, type_seeds);
        }
    }
    for ei in parsed.ext_items.len {
        if used_ext[ei] != 0 {
            scan_types_in_span(src, parsed.ext_items[ei].span, type_seeds);
        }
    }
    for pi in parsed.protos.len {
        if used_protos[pi] != 0 {
            scan_types_in_span(src, parsed.protos[pi].span, type_seeds);
        }
    }
    compute_type_closure_blob(tg, src, type_seeds[..], tdecl_order);

    out_buf.clear();
    out_buf.append("#include \"");
    out_buf.append(opt_hdr_rel[..]);
    out_buf.append("\"\n");
    if tdecl_order.len > 0 {
        out_buf.append("#pragma pack(push, 1)\n");
        for ti in tdecl_order {
            if core_tdecl_flags[ti] == 0 {
                out_buf.append(span_slice(src, parsed.tdecls[ti].span));
                out_buf.push('\n');
            }
        }
        out_buf.append("#pragma pack(pop)\n");
    }
    if entry_uses_gl && parsed.gs_globals_block.end > parsed.gs_globals_block.start {
        emit_globals_block_extern(src, parsed.gs_globals_block, out_buf);
    }
    for gi in parsed.data_items.len {
        if used_globals[gi] != 0 {
            emit_data_extern_decl(src, parsed.data_items[gi], out_buf);
        }
    }
    for ci in canon.entries.len {
        if used_consts[ci] != 0 {
            emit_canon_extern_decl(src, canon.entries[ci], out_buf);
        }
    }
    for ei in parsed.ext_items.len {
        if used_ext[ei] != 0 && parsed.ext_items[ei].kind == DECL_DL_PTR {
            emit_ext_item_decl(src, parsed.ext_items[ei], out_buf);
        }
    }
    for ei in parsed.ext_items.len {
        if used_ext[ei] != 0 && parsed.ext_items[ei].kind != DECL_DL_PTR {
            emit_ext_item_decl(src, parsed.ext_items[ei], out_buf);
        }
    }
    for pi in parsed.protos.len {
        if used_protos[pi] != 0 {
            emit_strip_static_and_inline(span_slice(src, parsed.protos[pi].span), true, out_buf);
            out_buf.push('\n');
        }
    }
    for ti in thunk_fn_indices.len {
        if used_protos[parsed.protos.len + ti] != 0 {
            let fi = thunk_fn_indices[ti];
            out_buf.append("void ");
            out_buf.append(span_slice(src, parsed.fns[fi].name));
            out_buf.append("(uint8_t *p);\n");
        }
    }
    out_buf.push('\n');
    out_buf.append(rewritten_buf[..]);

    emit_shard_path_str(opt_out_dir[..], opt_src_subdir[..], "gs_entry.c", c_path_buf);
    guard push_emitted_shard(out, "gs_entry", "_entry", SHARD_ENTRY, c_path_buf[..], out_buf[..], entry_fn_cnt, opt_emit_f) else {
        return false;
    }

    build_spec_families_json(src, parsed, out.spec_families_json);
    return true;
}
