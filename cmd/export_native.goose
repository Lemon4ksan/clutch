// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Sidecar `.build` parser and native C source/header bundler for `clutch export`.
namespace clutch_cli;

import std;
import os;
import core.bytes;
import core.path;
import sys.fs;

const EXP_SCOPE_ALL:   i32 = 0;
const EXP_SCOPE_WIN:   i32 = 1;
const EXP_SCOPE_LINUX: i32 = 2;
const EXP_SCOPE_MACOS: i32 = 3;

const EXP_KIND_SRC:      i32 = 1;
const EXP_KIND_INC_DIR:  i32 = 2;
const EXP_KIND_DEF:      i32 = 3;
const EXP_KIND_FLG_CC:   i32 = 4;
const EXP_KIND_FLG_MSVC: i32 = 5;
const EXP_KIND_LIB:      i32 = 6;
const EXP_KIND_HDR:      i32 = 7;
const EXP_KIND_TODO:     i32 = 8;

const GOOSE_H_COMPAT: const u8[:] = "#ifndef GOOSE_H\n#define GOOSE_H\n\n#include <stdint.h>\n#include <string.h>\n\ntypedef struct {\n    uint8_t *top;\n} gs_stack;\n\n#pragma pack(push, 1)\ntypedef struct { uint8_t *base; int64_t len; } gs_rhdr;\ntypedef struct { gs_rhdr *hdr; gs_stack *stk; } gs_rref;\n#pragma pack(pop)\n\nstatic inline void gs_bld_append(gs_rref b, const void *p, int64_t n) {\n    if (n <= 0) return;\n    memcpy(b.stk->top, p, (size_t)n);\n    b.stk->top += n;\n    b.hdr->len += n;\n}\n\n#endif\n";

struct ExportNativeItem {
    scope: i32             = EXP_SCOPE_ALL,
    kind:  i32             = EXP_KIND_SRC,
    val:   clutch::PathRef = clutch::PathRef { .. },
}

root struct ExportNativeBundle {
    arena:           clutch::PathOverflowArena = clutch::PathOverflowArena { .. },
    items:           ExportNativeItem[>..]     = [],
    copied_sources:  ExportNativeItem[>..]     = [],
    copied_inc_dirs: ExportNativeItem[>..]     = [],
    copied_files:    clutch::PathRef[>..]      = [],
    needs_goose_h:   bool                      = false,
}

fn bundle_has_item(
    list:  const ExportNativeItem[:],
    arena: const clutch::PathOverflowArena&,
    scope: i32,
    kind:  i32,
    val:   const u8[:],
) -> bool {
    for &it in list {
        if it.scope == scope && it.kind == kind && clutch::path_ref_view(it.val, arena) == val {
            return true;
        }
    }
    return false;
}

fn bundle_push_item(
    list:  ExportNativeItem[>..]&,
    arena: clutch::PathOverflowArena&,
    scope: i32,
    kind:  i32,
    val:   const u8[:],
) {
    guard val.len > 0 else { return; }
    if bundle_has_item(list[..], arena, scope, kind, val) { return; }
    var item = ExportNativeItem { scope: scope, kind: kind, .. };
    if clutch::path_ref_set(item.val, arena, val) {
        list.push(item);
    }
}

fn bundle_has_copied_file(bundle: const ExportNativeBundle&, path: const u8[:]) -> bool {
    for &cf in bundle.copied_files {
        if clutch::path_ref_view(cf, bundle.arena) == path {
            return true;
        }
    }
    return false;
}

fn bundle_mark_copied_file(bundle: ExportNativeBundle&, path: const u8[:]) {
    if bundle_has_copied_file(bundle, path) { return; }
    var r = clutch::PathRef { .. };
    if clutch::path_ref_set(r, bundle.arena, path) {
        bundle.copied_files.push(r);
    }
}

fn split_key_scope(key: const u8[:]) -> const u8[:], i32 {
    if key.len > 8 && clutch::ends_with(key, "_windows") {
        return key[..key.len - 8], EXP_SCOPE_WIN;
    }
    if key.len > 6 && clutch::ends_with(key, "_linux") {
        return key[..key.len - 6], EXP_SCOPE_LINUX;
    }
    if key.len > 6 && clutch::ends_with(key, "_macos") {
        return key[..key.len - 6], EXP_SCOPE_MACOS;
    }
    return key, EXP_SCOPE_ALL;
}

fn map_build_base_kind(base_key: const u8[:]) -> i32 {
    if base_key == "c_sources" { return EXP_KIND_SRC; }
    if base_key == "c_include" { return EXP_KIND_INC_DIR; }
    if base_key == "c_headers" { return EXP_KIND_HDR; }
    if base_key == "c_defines" { return EXP_KIND_DEF; }
    if base_key == "c_flags_cc" { return EXP_KIND_FLG_CC; }
    if base_key == "c_flags_msvc" { return EXP_KIND_FLG_MSVC; }
    if base_key == "c_libs" { return EXP_KIND_LIB; }
    return 0;
}

fn skip_line_comment(src: const u8[:], pos: i64&) -> bool {
    let n = src.len;
    guard pos + 1 < n && src[pos] == '/' && src[pos + 1] == '/' else { return false; }
    pos += 2;
    while pos < n && src[pos] != '\n' { pos++; }
    return true;
}

fn skip_block_comment(src: const u8[:], pos: i64&) -> bool {
    let n = src.len;
    guard pos + 1 < n && src[pos] == '/' && src[pos + 1] == '*' else { return false; }
    pos += 2;
    while pos + 1 < n {
        if src[pos] == '*' && src[pos + 1] == '/' {
            pos += 2;
            return true;
        }
        pos++;
    }
    pos = n;
    return true;
}

fn skip_build_ws_and_comments(src: const u8[:], pos: i64&) {
    let n = src.len;
    while pos < n {
        if clutch::is_ascii_space(src[pos]) {
            pos++;
            continue;
        }
        if skip_line_comment(src, pos) || skip_block_comment(src, pos) {
            continue;
        }
        break;
    }
}

fn decode_build_escape(esc: u8) -> u8 {
    if esc == 'n' { return '\n'; }
    if esc == 'r' { return '\r'; }
    if esc == 't' { return '\t'; }
    return esc;
}

fn read_build_quoted_str(src: const u8[:], pos: i64&, out: u8[>..]&) -> bool {
    out.clear();
    let n = src.len;
    guard pos < n && src[pos] == '"' else { return false; }
    pos++;
    while pos < n {
        let c = src[pos];
        pos++;
        if c == '"' { return true; }
        if c == '\\' && pos < n {
            out.push(decode_build_escape(src[pos]));
            pos++;
            continue;
        }
        out.push(c);
    }
    return false;
}

fn read_build_ident(src: const u8[:], pos: i64&) -> const u8[:] {
    let start = pos;
    let n = src.len;
    while pos < n {
        let c = src[pos];
        let is_id = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            clutch::is_ascii_digit(c) || c == '_';
        if !is_id { break; }
        pos++;
    }
    return src[start..pos];
}

fn skip_build_scalar_to_delim(src: const u8[:], pos: i64&, stop_comma: bool) {
    let n = src.len;
    while pos < n {
        let c = src[pos];
        if c == ';' || (stop_comma && (c == ',' || c == ']')) { return; }
        pos++;
    }
}

fn consume_optional_semi(src: const u8[:], pos: i64&) {
    skip_build_ws_and_comments(src, pos);
    if pos < src.len && src[pos] == ';' { pos++; }
}

fn step_build_list_elem(
    src:    const u8[:],
    pos:    i64&,
    scope:  i32,
    kind:   i32,
    bundle: ExportNativeBundle&,
    tmp:    u8[>..]&,
) {
    if read_build_quoted_str(src, pos, tmp) {
        if kind > 0 {
            bundle_push_item(bundle.items, bundle.arena, scope, kind, tmp[..]);
        }
    } else {
        skip_build_scalar_to_delim(src, pos, true);
    }
    skip_build_ws_and_comments(src, pos);
    if pos < src.len && src[pos] == ',' { pos++; }
}

fn parse_build_list_items(
    src:    const u8[:],
    pos:    i64&,
    scope:  i32,
    kind:   i32,
    bundle: ExportNativeBundle&,
    tmp:    u8[>..]&,
) {
    let n = src.len;
    pos++;
    while pos < n {
        skip_build_ws_and_comments(src, pos);
        if pos >= n { break; }
        if src[pos] == ']' {
            pos++;
            break;
        }
        step_build_list_elem(src, pos, scope, kind, bundle, tmp);
    }
}

fn parse_build_value_items(
    src:    const u8[:],
    pos:    i64&,
    scope:  i32,
    kind:   i32,
    bundle: ExportNativeBundle&,
    tmp:    u8[>..]&,
) {
    skip_build_ws_and_comments(src, pos);
    let n = src.len;
    guard pos < n else { return; }

    if src[pos] == '"' {
        if read_build_quoted_str(src, pos, tmp) && kind > 0 {
            bundle_push_item(bundle.items, bundle.arena, scope, kind, tmp[..]);
        }
        consume_optional_semi(src, pos);
        return;
    }

    if src[pos] == '[' {
        parse_build_list_items(src, pos, scope, kind, bundle, tmp);
    } else {
        skip_build_scalar_to_delim(src, pos, false);
    }
    consume_optional_semi(src, pos);
}

fn parse_build_assignment(
    src:      const u8[:],
    pos:      i64&,
    key:      const u8[:],
    bundle:   ExportNativeBundle&,
    val_buf:  u8[>..]&,
    note_buf: u8[>..]&,
) {
    skip_build_ws_and_comments(src, pos);
    guard pos < src.len && src[pos] == '=' else { return; }
    pos++;
    let base_key, scope = split_key_scope(key);
    if base_key == "cmake_target" {
        skip_build_ws_and_comments(src, pos);
        if read_build_quoted_str(src, pos, val_buf) {
            note_buf.clear();
            note_buf.append("cmake_target=");
            note_buf.append(val_buf[..]);
            bundle_push_item(bundle.items, bundle.arena, EXP_SCOPE_ALL, EXP_KIND_TODO, note_buf[..]);
        }
        skip_build_scalar_to_delim(src, pos, false);
        consume_optional_semi(src, pos);
        return;
    }
    let kind = map_build_base_kind(base_key);
    parse_build_value_items(src, pos, scope, kind, bundle, val_buf);
}

fn parse_build_sidecar_text(src: const u8[:], bundle: ExportNativeBundle&) {
    var pos: i64 = 0;
    let n = src.len;
    var val_buf:  u8[>..] = [];
    var note_buf: u8[>..] = [];
    while pos < n {
        skip_build_ws_and_comments(src, pos);
        if pos >= n { break; }
        let key = read_build_ident(src, pos);
        if key.len == 0 {
            pos++;
            continue;
        }
        parse_build_assignment(src, pos, key, bundle, val_buf, note_buf);
    }
}

fn sanitize_native_rel(raw: const u8[:], out: u8[>..]&) {
    out.clear();
    var norm: u8[>..] = [];
    clutch::normalize_slashes(raw, norm);
    var s: const u8[:] = norm[..];
    if s.len >= 2 && s[1] == ':' {
        s = s[2..];
    }
    while s.len > 0 && s[0] == '/' { s = s[1..]; }
    while s.len > 0 {
        let seg, rest = clutch::take_next_delim(s, '/');
        s = rest;
        if seg.len == 0 || seg == "." || seg == ".." { continue; }
        if out.len > 0 { out.push('/'); }
        out.append(seg);
    }
    if out.len == 0 { out.append("asset"); }
}

fn enqueue_sibling_pair(
    q_src:   clutch::PathRef[>..]&,
    q_dst:   clutch::PathRef[>..]&,
    q_arena: clutch::PathOverflowArena&,
    src_p:   const u8[:],
    dst_p:   const u8[:],
) {
    var sr = clutch::PathRef { .. };
    var dr = clutch::PathRef { .. };
    if clutch::path_ref_set(sr, q_arena, src_p) && clutch::path_ref_set(dr, q_arena, dst_p) {
        q_src.push(sr);
        q_dst.push(dr);
    }
}

fn process_one_sibling_line(
    line:     const u8[:],
    src_dir:  const u8[:],
    dst_dir:  const u8[:],
    bundle:   ExportNativeBundle&,
    q_src:    clutch::PathRef[>..]&,
    q_dst:    clutch::PathRef[>..]&,
    q_arena:  clutch::PathOverflowArena&,
    sib_src:  u8[>..]&,
    sib_dst:  u8[>..]&,
    sib_par:  u8[>..]&,
    safe_rel: u8[>..]&,
) {
    let inc = extract_local_include(line);
    if inc.len == 0 || inc == "goose.h" || inc == "common_rt.h" { return; }
    sib_src.clear();
    sib_src.append(src_dir);
    sib_src.push('/');
    sib_src.append(inc);
    guard file_exists(sib_src[..]) else { return; }

    sanitize_native_rel(inc, safe_rel);
    sib_dst.clear();
    sib_dst.append(dst_dir);
    sib_dst.push('/');
    sib_dst.append(safe_rel[..]);
    if bundle_has_copied_file(bundle, sib_dst[..]) { return; }

    dir_of_path(sib_dst[..], sib_par);
    if sib_par.len > 0 { let _ = clutch_sys::mkdir_p(sib_par[..]); }
    if clutch_sys::copy_file(sib_src[..], sib_dst[..]) {
        bundle_mark_copied_file(bundle, sib_dst[..]);
        enqueue_sibling_pair(q_src, q_dst, q_arena, sib_src[..], sib_dst[..]);
    }
}

fn scan_one_sibling_includes(
    src_file_path: const u8[:],
    dst_file_path: const u8[:],
    bundle:        ExportNativeBundle&,
    q_src:         clutch::PathRef[>..]&,
    q_dst:         clutch::PathRef[>..]&,
    q_arena:       clutch::PathOverflowArena&,
) {
    var txt: u8[>..] = [];
    guard read_file(src_file_path, txt) else { return; }
    if clutch::index_of(txt[..], "\"goose.h\"") >= 0 {
        bundle.needs_goose_h = true;
    }

    var src_dir: u8[>..] = [];
    var dst_dir: u8[>..] = [];
    dir_of_path(src_file_path, src_dir);
    dir_of_path(dst_file_path, dst_dir);
    guard src_dir.len > 0 && dst_dir.len > 0 else { return; }

    var rem:      const u8[:] = txt[..];
    var sib_src:  u8[>..]     = [];
    var sib_dst:  u8[>..]     = [];
    var sib_par:  u8[>..]     = [];
    var safe_rel: u8[>..]     = [];
    while rem.len > 0 {
        let line, rest = clutch::take_next_line(rem);
        rem = rest;
        process_one_sibling_line(
            line, src_dir[..], dst_dir[..], bundle,
            q_src, q_dst, q_arena, sib_src, sib_dst, sib_par, safe_rel,
        );
    }
}

fn copy_export_sibling_headers(
    src_file_path: const u8[:],
    dst_file_path: const u8[:],
    bundle:        ExportNativeBundle&,
) {
    var q_arena = clutch::PathOverflowArena { .. };
    var q_src: clutch::PathRef[>..] = [];
    var q_dst: clutch::PathRef[>..] = [];
    enqueue_sibling_pair(q_src, q_dst, q_arena, src_file_path, dst_file_path);

    var head: i64 = 0;
    while head < 256 {
        let cur_len = q_src.len;
        if head >= cur_len { break; }
        let sp = clutch::path_ref_view(q_src[head], q_arena);
        let dp = clutch::path_ref_view(q_dst[head], q_arena);
        head++;
        scan_one_sibling_includes(sp, dp, bundle, q_src, q_dst, q_arena);
    }
}

fn copy_export_native_file(
    pkg_dir:  const u8[:],
    out_dir:  const u8[:],
    sub_root: const u8[:],
    raw_rel:  const u8[:],
    dst_rel:  u8[>..]&,
    bundle:   ExportNativeBundle&,
) -> bool {
    dst_rel.clear();
    var src_p: u8[>..] = [];
    if file_exists(raw_rel) && !is_dir(raw_rel) {
        src_p.append(raw_rel);
    } else {
        src_p.append(pkg_dir);
        src_p.push('/');
        src_p.append(raw_rel);
    }
    guard file_exists(src_p[..]) else { return false; }

    var safe_rel: u8[>..] = [];
    sanitize_native_rel(raw_rel, safe_rel);
    dst_rel.append(sub_root);
    dst_rel.push('/');
    dst_rel.append(safe_rel[..]);

    var dst_full: u8[>..] = [];
    dst_full.append(out_dir);
    dst_full.push('/');
    dst_full.append(dst_rel[..]);
    if bundle_has_copied_file(bundle, dst_full[..]) { return true; }

    var par: u8[>..] = [];
    dir_of_path(dst_full[..], par);
    guard par.len == 0 || clutch_sys::mkdir_p(par[..]) else { return false; }
    guard clutch_sys::copy_file(src_p[..], dst_full[..]) else { return false; }

    bundle_mark_copied_file(bundle, dst_full[..]);
    copy_export_sibling_headers(src_p[..], dst_full[..], bundle);
    return true;
}

fn copy_export_include_dir(
    pkg_dir: const u8[:],
    out_dir: const u8[:],
    raw_rel: const u8[:],
    scope:   i32,
    bundle:  ExportNativeBundle&,
) {
    var src_dir: u8[>..] = [];
    if is_dir(raw_rel) {
        src_dir.append(raw_rel);
    } else {
        src_dir.append(pkg_dir);
        src_dir.push('/');
        src_dir.append(raw_rel);
    }
    guard is_dir(src_dir[..]) else { return; }

    var safe_rel: u8[>..] = [];
    sanitize_native_rel(raw_rel, safe_rel);
    var inc_rel: u8[>..] = [];
    inc_rel.append("include/native/");
    inc_rel.append(safe_rel[..]);
    bundle_push_item(bundle.copied_inc_dirs, bundle.arena, scope, EXP_KIND_INC_DIR, inc_rel[..]);

    var walked: u8[>..] = [];
    guard clutch_sys::walk_files(src_dir[..], walked) else { return; }
    var rem:   const u8[:] = walked[..];
    var f_src: u8[>..]     = [];
    var f_dst: u8[>..]     = [];
    var f_par: u8[>..]     = [];
    while rem.len > 0 {
        let rel, rest = clutch::take_next_line(rem);
        rem = rest;
        if rel.len == 0 { continue; }
        f_src.clear();
        f_src.append(src_dir[..]);
        f_src.push('/');
        f_src.append(rel);
        f_dst.clear();
        f_dst.append(out_dir);
        f_dst.push('/');
        f_dst.append(inc_rel[..]);
        f_dst.push('/');
        f_dst.append(rel);
        if bundle_has_copied_file(bundle, f_dst[..]) { continue; }
        dir_of_path(f_dst[..], f_par);
        if f_par.len > 0 { let _ = clutch_sys::mkdir_p(f_par[..]); }
        if clutch_sys::copy_file(f_src[..], f_dst[..]) {
            bundle_mark_copied_file(bundle, f_dst[..]);
        }
    }
}

fn collect_extra_build_todos(
    src_dir:       const u8[:],
    primary_build: const u8[:],
    bundle:        ExportNativeBundle&,
) {
    var entries: u8[>..] = [];
    guard list_dir(src_dir, entries) else { return; }
    var rem:      const u8[:] = entries[..];
    var note_buf: u8[>..]     = [];
    while rem.len > 0 {
        let nm, rest = clutch::take_next_line(rem);
        rem = rest;
        guard clutch::ends_with(nm, ".build") else { continue; }
        note_buf.clear();
        note_buf.append(src_dir);
        note_buf.push('/');
        note_buf.append(nm);
        if note_buf[..] != primary_build {
            bundle_push_item(bundle.items, bundle.arena, EXP_SCOPE_ALL, EXP_KIND_TODO, note_buf[..]);
        }
    }
}

fn bundle_one_native_asset(
    it:      const ExportNativeItem&,
    src_dir: const u8[:],
    out_dir: const u8[:],
    bundle:  ExportNativeBundle&,
    dst_rel: u8[>..]&,
    has_hdr: bool&,
) {
    let v = clutch::path_ref_view(it.val, bundle.arena);
    if it.kind == EXP_KIND_SRC {
        if copy_export_native_file(src_dir, out_dir, "native", v, dst_rel, bundle) {
            bundle_push_item(bundle.copied_sources, bundle.arena, it.scope, EXP_KIND_SRC, dst_rel[..]);
        }
    } else if it.kind == EXP_KIND_HDR {
        if copy_export_native_file(src_dir, out_dir, "include/native", v, dst_rel, bundle) {
            has_hdr = true;
        }
    } else if it.kind == EXP_KIND_INC_DIR {
        copy_export_include_dir(src_dir, out_dir, v, it.scope, bundle);
    }
}

fn ensure_goose_h_if_needed(out_dir: const u8[:], bundle: const ExportNativeBundle&) {
    guard bundle.needs_goose_h else { return; }
    var gh_path: u8[>..] = [];
    gh_path.append(out_dir);
    gh_path.append("/include/goose.h");
    if !file_exists(gh_path[..]) {
        let _ = write_file(gh_path[..], GOOSE_H_COMPAT);
    }
}

fn collect_and_bundle_native(
    src_file: const u8[:],
    stem:     const u8[:],
    out_dir:  const u8[:],
    bundle:   ExportNativeBundle&,
) {
    var src_dir: u8[>..] = [];
    dir_of_path(src_file, src_dir);
    if src_dir.len == 0 { src_dir.append("."); }

    var primary_build: u8[>..] = [];
    primary_build.append(src_dir[..]);
    primary_build.push('/');
    primary_build.append(stem);
    primary_build.append(".build");

    collect_extra_build_todos(src_dir[..], primary_build[..], bundle);
    if file_exists(primary_build[..]) {
        var build_txt: u8[>..] = [];
        if read_file(primary_build[..], build_txt) {
            parse_build_sidecar_text(build_txt[..], bundle);
        }
    }

    var dst_rel: u8[>..] = [];
    var has_hdr = false;
    let n_items = bundle.items.len;
    for idx in n_items {
        let it = bundle.items[idx];
        bundle_one_native_asset(it, src_dir[..], out_dir, bundle, dst_rel, has_hdr);
    }
    if has_hdr {
        bundle_push_item(bundle.copied_inc_dirs, bundle.arena, EXP_SCOPE_ALL, EXP_KIND_INC_DIR, "include/native");
    }
    ensure_goose_h_if_needed(out_dir, bundle);
}
