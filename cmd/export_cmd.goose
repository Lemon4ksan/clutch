// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// `clutch export`: portable multi-file C99/C11 + CMakeLists.txt + Makefile + compile_commands.json generator.
namespace clutch_cli;

import std;
import os;
import core.bytes;
import core.config;
import core.path;
import split.scanner;
import split.canon;
import split.type_closure;
import split.partition;
import split.emit;
import sys.proc;
import sys.fs;
import driver.argv;
import driver.toolchain;
import driver.linker;
import .export_native;

fn path_stem_slice(path: const u8[:]) -> const u8[:] {
    var last_sep: i64 = -1;
    for i in path.len {
        if path[i] == '/' || path[i] == '\\' { last_sep = i; }
    }
    var base = if last_sep >= 0 && last_sep + 1 < path.len { path[last_sep + 1..] } else { path };
    let dot = clutch::last_index_of_byte(base, '.');
    if dot > 0 && dot < base.len { base = base[..dot]; }
    return base;
}

fn extract_local_include(line: const u8[:]) -> const u8[:] {
    let t = clutch::trim_ascii(line);
    if !clutch::starts_with(t, "#include \"") || t.len <= 11 { return ""; }
    let rest = t[10..];
    let q2 = clutch::index_of_byte(rest, '"');
    if q2 <= 0 || q2 > rest.len { return ""; }
    return rest[..q2];
}

fn copy_one_sibling(h_dir: const u8[:], ext_inc_dir: const u8[:], sib: const u8[:]) {
    var sib_src: u8[>..] = [];
    sib_src.append(h_dir);
    sib_src.push('/');
    sib_src.append(sib);
    if file_exists(sib_src[..]) {
        var sib_dst: u8[>..] = [];
        sib_dst.append(ext_inc_dir);
        sib_dst.push('/');
        sib_dst.append(sib);
        var sib_parent: u8[>..] = [];
        dir_of_path(sib_dst[..], sib_parent);
        if sib_parent.len > 0 { let _ = clutch_sys::mkdir_p(sib_parent[..]); }
        let _ = clutch_sys::copy_file(sib_src[..], sib_dst[..]);
    }
}

fn copy_sibling_includes(hdr_path: const u8[:], ext_inc_dir: const u8[:]) {
    var h_txt: u8[>..] = [];
    var h_dir: u8[>..] = [];
    dir_of_path(hdr_path, h_dir);
    if !read_file(hdr_path, h_txt) || h_dir.len == 0 { return; }
    var h_rem: const u8[:] = h_txt[..];
    while h_rem.len > 0 {
        let hl, hrest = clutch::take_next_line(h_rem);
        h_rem = hrest;
        let sib = extract_local_include(hl);
        if sib.len > 0 {
            copy_one_sibling(h_dir[..], ext_inc_dir, sib);
        }
    }
}

fn bundle_local_includes(
    common_rt_path: const u8[:],
    src_dir:        const u8[:],
    ext_inc_dir:    const u8[:],
) {
    var txt: u8[>..] = [];
    guard read_file(common_rt_path, txt) else { return; }
    var rewritten: u8[>..] = [];
    var changed = false;
    var rem:   const u8[:] = txt[..];
    var src_p: u8[>..]     = [];
    var dst_p: u8[>..]     = [];
    while rem.len > 0 {
        let line, rest = clutch::take_next_line(rem);
        rem = rest;
        let inc_rel = extract_local_include(line);
        if inc_rel.len > 0 {
            src_p.clear();
            if file_exists(inc_rel) {
                src_p.append(inc_rel);
            } else {
                src_p.append(src_dir);
                src_p.push('/');
                src_p.append(inc_rel);
            }
            if file_exists(src_p[..]) {
                let _ = clutch_sys::mkdir_p(ext_inc_dir);
                var bn_start: i64 = 0;
                for k in inc_rel.len {
                    if inc_rel[k] == '/' || inc_rel[k] == '\\' { bn_start = k + 1; }
                }
                let bn = inc_rel[bn_start..];
                dst_p.clear();
                dst_p.append(ext_inc_dir);
                dst_p.push('/');
                dst_p.append(bn);
                if clutch_sys::copy_file(src_p[..], dst_p[..]) {
                    copy_sibling_includes(src_p[..], ext_inc_dir);
                    rewritten.append("#include \"ext/");
                    rewritten.append(bn);
                    rewritten.append("\"\n");
                    changed = true;
                    continue;
                }
            }
        }
        rewritten.append(line);
        rewritten.push('\n');
    }
    if changed {
        let _ = write_file(common_rt_path, rewritten[..]);
    }
}

fn write_out_subfile(out_dir: const u8[:], rel: const u8[:], body: const u8[:]) -> bool {
    var p: u8[>..] = [];
    p.append(out_dir);
    p.push('/');
    p.append(rel);
    return write_file(p[..], body);
}

fn bundle_has_scope_kind(bundle: const ExportNativeBundle&, scope: i32, kind: i32) -> bool {
    let list: const ExportNativeItem[:] = if kind == EXP_KIND_SRC {
        bundle.copied_sources[..]
    } else if kind == EXP_KIND_INC_DIR {
        bundle.copied_inc_dirs[..]
    } else {
        bundle.items[..]
    };
    for &it in list {
        if it.scope == scope && it.kind == kind { return true; }
    }
    return false;
}

fn is_safe_target_byte(c: u8) -> bool {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-';
}

fn sanitize_export_target_name(raw: const u8[:], out: u8[>..]&) {
    out.clear();
    for i in raw.len {
        let c = raw[i];
        out.push(if is_safe_target_byte(c) { c } else { '_' });
    }
    if out.len == 0 {
        out.append("app");
        return;
    }
    if out[0] == '-' {
        var prefixed: u8[>..] = [];
        prefixed.push('_');
        prefixed.append(out[..]);
        out.clear();
        out.append(prefixed[..]);
    }
}

fn append_cmake_escaped_bytes(cm: u8[>..]&, s: const u8[:]) {
    for i in s.len {
        let c = s[i];
        if c == '\\' || c == '"' { cm.push('\\'); }
        cm.push(c);
    }
}

fn append_cmake_quoted(cm: u8[>..]&, prefix: const u8[:], val: const u8[:]) {
    cm.push('"');
    append_cmake_escaped_bytes(cm, prefix);
    append_cmake_escaped_bytes(cm, val);
    cm.push('"');
}

fn append_cmake_items_cmd(
    cm:          u8[>..]&,
    indent:      const u8[:],
    cmd:         const u8[:],
    target_name: const u8[:],
    vis:         const u8[:],
    prefix:      const u8[:],
    list:        const ExportNativeItem[:],
    arena:       const clutch::PathOverflowArena&,
    scope:       i32,
    kind:        i32,
) {
    var has_any = false;
    for &it in list {
        if it.scope == scope && it.kind == kind {
            has_any = true;
            break;
        }
    }
    guard has_any else { return; }
    cm.append(indent);
    cm.append(cmd);
    cm.push('(');
    cm.append(target_name);
    cm.push(' ');
    cm.append(vis);
    for &it in list {
        if it.scope != scope || it.kind != kind { continue; }
        cm.push(' ');
        append_cmake_quoted(cm, prefix, clutch::path_ref_view(it.val, arena));
    }
    cm.append(")\n");
}

fn append_cmake_scope_block(
    cm:          u8[>..]&,
    target_name: const u8[:],
    indent:      const u8[:],
    scope:       i32,
    bundle:      const ExportNativeBundle&,
    sys_libs:    const u8[:],
) {
    append_cmake_items_cmd(cm, indent, "target_sources", target_name, "PRIVATE", "", bundle.copied_sources[..], bundle.arena, scope, EXP_KIND_SRC);
    append_cmake_items_cmd(cm, indent, "target_include_directories", target_name, "PUBLIC", "${CMAKE_CURRENT_SOURCE_DIR}/", bundle.copied_inc_dirs[..], bundle.arena, scope, EXP_KIND_INC_DIR);
    append_cmake_items_cmd(cm, indent, "target_compile_definitions", target_name, "PRIVATE", "", bundle.items[..], bundle.arena, scope, EXP_KIND_DEF);

    if bundle_has_scope_kind(bundle, scope, EXP_KIND_FLG_MSVC) {
        cm.append(indent);
        cm.append("if(MSVC)\n");
        var sub_ind: u8[..16] = [];
        sub_ind.append(indent);
        sub_ind.append("  ");
        append_cmake_items_cmd(cm, sub_ind[..], "target_compile_options", target_name, "PRIVATE", "", bundle.items[..], bundle.arena, scope, EXP_KIND_FLG_MSVC);
        cm.append(indent);
        cm.append("endif()\n");
    }
    if bundle_has_scope_kind(bundle, scope, EXP_KIND_FLG_CC) {
        cm.append(indent);
        cm.append("if(NOT MSVC)\n");
        var sub_ind: u8[..16] = [];
        sub_ind.append(indent);
        sub_ind.append("  ");
        append_cmake_items_cmd(cm, sub_ind[..], "target_compile_options", target_name, "PRIVATE", "", bundle.items[..], bundle.arena, scope, EXP_KIND_FLG_CC);
        cm.append(indent);
        cm.append("endif()\n");
    }

    let has_libs = bundle_has_scope_kind(bundle, scope, EXP_KIND_LIB);
    if sys_libs.len > 0 || has_libs {
        cm.append(indent);
        cm.append("target_link_libraries(");
        cm.append(target_name);
        cm.append(" PRIVATE");
        if sys_libs.len > 0 {
            cm.push(' ');
            cm.append(sys_libs);
        }
        for &it in bundle.items {
            if it.scope == scope && it.kind == EXP_KIND_LIB {
                cm.push(' ');
                cm.append(clutch::path_ref_view(it.val, bundle.arena));
            }
        }
        cm.append(")\n");
    }
}

fn cmake_has_scope_native(bundle: const ExportNativeBundle&, scope: i32) -> bool {
    return bundle_has_scope_kind(bundle, scope, EXP_KIND_SRC) ||
        bundle_has_scope_kind(bundle, scope, EXP_KIND_INC_DIR) ||
        bundle_has_scope_kind(bundle, scope, EXP_KIND_DEF) ||
        bundle_has_scope_kind(bundle, scope, EXP_KIND_FLG_CC) ||
        bundle_has_scope_kind(bundle, scope, EXP_KIND_FLG_MSVC) ||
        bundle_has_scope_kind(bundle, scope, EXP_KIND_LIB);
}

fn append_cmake_header_and_sources(
    cm:          u8[>..]&,
    target_name: const u8[:],
    lib_mode:    const u8[:],
    emit_res:    const clutch::EmitResult&,
    bundle:      const ExportNativeBundle&,
) {
    cm.append("cmake_minimum_required(VERSION 3.16)\nproject(");
    cm.append(target_name);
    cm.append(" C)\nset(CMAKE_C_STANDARD 11)\nset(CMAKE_C_STANDARD_REQUIRED ON)\n\nset(CLUTCH_SOURCES\n");
    for &s in emit_res.shards {
        cm.append("  src/");
        cm.append(s.name[..]);
        cm.append(".c\n");
    }
    for &nsrc in bundle.copied_sources {
        if nsrc.scope == EXP_SCOPE_ALL {
            cm.append("  ");
            append_cmake_quoted(cm, "", clutch::path_ref_view(nsrc.val, bundle.arena));
            cm.push('\n');
        }
    }
    cm.append(")\n\n");
    if lib_mode == "shared" || lib_mode == "static" {
        cm.append("add_library(");
        cm.append(target_name);
        cm.append(if lib_mode == "shared" { " SHARED ${CLUTCH_SOURCES})\n" } else { " STATIC ${CLUTCH_SOURCES})\n" });
    } else {
        cm.append("add_executable(");
        cm.append(target_name);
        cm.append(" ${CLUTCH_SOURCES})\n");
    }
    cm.append("target_include_directories(");
    cm.append(target_name);
    cm.append(" PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/include)\n");
}

fn append_cmake_todos(cm: u8[>..]&, target_name: const u8[:], bundle: const ExportNativeBundle&) {
    guard bundle_has_scope_kind(bundle, EXP_SCOPE_ALL, EXP_KIND_TODO) else { return; }
    cm.append("\n# TODO: additional/external native dependencies detected during export:\n");
    for &it in bundle.items {
        if it.scope == EXP_SCOPE_ALL && it.kind == EXP_KIND_TODO {
            cm.append("#   ");
            cm.append(clutch::path_ref_view(it.val, bundle.arena));
            cm.push('\n');
        }
    }
    cm.append("# target_link_libraries(");
    cm.append(target_name);
    cm.append(" PRIVATE <your_native_libs>)\n");
}

fn write_export_cmake(
    out_dir:     const u8[:],
    target_name: const u8[:],
    lib_mode:    const u8[:],
    emit_res:    const clutch::EmitResult&,
    bundle:      const ExportNativeBundle&,
) -> bool {
    var cm: u8[>..] = [];
    append_cmake_header_and_sources(cm, target_name, lib_mode, emit_res, bundle);

    append_cmake_items_cmd(cm, "", "target_include_directories", target_name, "PUBLIC", "${CMAKE_CURRENT_SOURCE_DIR}/", bundle.copied_inc_dirs[..], bundle.arena, EXP_SCOPE_ALL, EXP_KIND_INC_DIR);
    append_cmake_items_cmd(cm, "", "target_compile_definitions", target_name, "PRIVATE", "", bundle.items[..], bundle.arena, EXP_SCOPE_ALL, EXP_KIND_DEF);
    if bundle_has_scope_kind(bundle, EXP_SCOPE_ALL, EXP_KIND_FLG_MSVC) {
        cm.append("if(MSVC)\n");
        append_cmake_items_cmd(cm, "  ", "target_compile_options", target_name, "PRIVATE", "", bundle.items[..], bundle.arena, EXP_SCOPE_ALL, EXP_KIND_FLG_MSVC);
        cm.append("endif()\n");
    }
    if bundle_has_scope_kind(bundle, EXP_SCOPE_ALL, EXP_KIND_FLG_CC) {
        cm.append("if(NOT MSVC)\n");
        append_cmake_items_cmd(cm, "  ", "target_compile_options", target_name, "PRIVATE", "", bundle.items[..], bundle.arena, EXP_SCOPE_ALL, EXP_KIND_FLG_CC);
        cm.append("endif()\n");
    }
    append_cmake_items_cmd(cm, "", "target_link_libraries", target_name, "PRIVATE", "", bundle.items[..], bundle.arena, EXP_SCOPE_ALL, EXP_KIND_LIB);

    if cmake_has_scope_native(bundle, EXP_SCOPE_WIN) {
        cm.append("if(WIN32)\n");
        append_cmake_scope_block(cm, target_name, "  ", EXP_SCOPE_WIN, bundle, "");
        cm.append("elseif(UNIX AND NOT APPLE)\n");
    } else {
        cm.append("if(UNIX AND NOT APPLE)\n");
    }
    append_cmake_scope_block(cm, target_name, "  ", EXP_SCOPE_LINUX, bundle, "m pthread dl");
    cm.append("elseif(APPLE)\n");
    append_cmake_scope_block(cm, target_name, "  ", EXP_SCOPE_MACOS, bundle, "m pthread");
    cm.append("endif()\n");

    append_cmake_todos(cm, target_name, bundle);
    return write_out_subfile(out_dir, "CMakeLists.txt", cm[..]);
}

fn append_mk_item_token(mk: u8[>..]&, prefix: const u8[:], val: const u8[:], quote_spaces: bool) {
    let has_sp = clutch::index_of_byte(val, ' ') >= 0 || clutch::index_of_byte(prefix, ' ') >= 0;
    if quote_spaces && has_sp {
        mk.append(prefix);
        mk.push('"');
        mk.append(val);
        mk.push('"');
    } else {
        mk.append(prefix);
        mk.append(val);
    }
}

fn append_mk_items(
    mk:     u8[>..]&,
    lhs:    const u8[:],
    prefix: const u8[:],
    list:   const ExportNativeItem[:],
    arena:  const clutch::PathOverflowArena&,
    scope:  i32,
    kind:   i32,
) {
    var has_any = false;
    for &it in list {
        if it.scope == scope && it.kind == kind {
            has_any = true;
            break;
        }
    }
    guard has_any else { return; }
    let quote_spaces = lhs != "SRCS +=";
    mk.append(lhs);
    for &it in list {
        if it.scope != scope || it.kind != kind { continue; }
        mk.push(' ');
        append_mk_item_token(mk, prefix, clutch::path_ref_view(it.val, arena), quote_spaces);
    }
    mk.push('\n');
}

fn append_mk_scope_section(
    mk:       u8[>..]&,
    scope:    i32,
    bundle:   const ExportNativeBundle&,
    sys_libs: const u8[:],
) {
    append_mk_items(mk, "SRCS +=", "", bundle.copied_sources[..], bundle.arena, scope, EXP_KIND_SRC);
    append_mk_items(mk, "CFLAGS +=", "-I", bundle.copied_inc_dirs[..], bundle.arena, scope, EXP_KIND_INC_DIR);
    append_mk_items(mk, "CFLAGS +=", "-D", bundle.items[..], bundle.arena, scope, EXP_KIND_DEF);
    append_mk_items(mk, "CFLAGS +=", "", bundle.items[..], bundle.arena, scope, EXP_KIND_FLG_CC);
    if sys_libs.len > 0 || bundle_has_scope_kind(bundle, scope, EXP_KIND_LIB) {
        mk.append("LDFLAGS +=");
        if sys_libs.len > 0 {
            mk.push(' ');
            mk.append(sys_libs);
        }
        for &it in bundle.items {
            if it.scope == scope && it.kind == EXP_KIND_LIB {
                mk.append(" -l");
                mk.append(clutch::path_ref_view(it.val, bundle.arena));
            }
        }
        mk.push('\n');
    }
}

fn append_mk_target_rules(mk: u8[>..]&, target_name: const u8[:], lib_mode: const u8[:]) {
    if lib_mode == "shared" {
        mk.append("TARGET = lib");
        mk.append(target_name);
        mk.append("$(SHARED_EXT)\n\n$(TARGET): $(OBJS)\n\t$(CC) $(SHARED_FLAGS) -o $@ $(OBJS) $(LDFLAGS)\n");
    } else if lib_mode == "static" {
        mk.append("TARGET = lib");
        mk.append(target_name);
        mk.append(".a\n\n$(TARGET): $(OBJS)\n\t$(AR) rcs $@ $(OBJS)\n");
    } else {
        mk.append("TARGET = ");
        mk.append(target_name);
        mk.append("$(TARGET_EXT)\n\n$(TARGET): $(OBJS)\n\t$(CC) -o $@ $(OBJS) $(LDFLAGS)\n");
    }
    mk.append("\n%.o: %.c include/common_rt.h\n\t$(CC) $(CFLAGS) -c \"$<\" -o \"$@\"\n\nclean:\n\trm -f $(OBJS) $(TARGET)\n");
}

fn write_export_makefile(
    out_dir:     const u8[:],
    target_name: const u8[:],
    lib_mode:    const u8[:],
    emit_res:    const clutch::EmitResult&,
    bundle:      const ExportNativeBundle&,
) -> bool {
    var mk: u8[>..] = [];
    mk.append("ifeq ($(OS),Windows_NT)\nifeq ($(origin CC),default)\nCC = gcc\nendif\nelse\nifeq ($(origin CC),default)\nCC = cc\nendif\nUNAME_S := $(shell uname -s)\nendif\n\nCFLAGS ?= -O2 -std=c11 -Iinclude");
    if lib_mode == "shared" { mk.append(" -fPIC"); }
    mk.push('\n');
    append_mk_items(mk, "CFLAGS +=", "-I", bundle.copied_inc_dirs[..], bundle.arena, EXP_SCOPE_ALL, EXP_KIND_INC_DIR);
    append_mk_items(mk, "CFLAGS +=", "-D", bundle.items[..], bundle.arena, EXP_SCOPE_ALL, EXP_KIND_DEF);
    append_mk_items(mk, "CFLAGS +=", "", bundle.items[..], bundle.arena, EXP_SCOPE_ALL, EXP_KIND_FLG_CC);
    mk.append("LDFLAGS ?=\n");
    append_mk_items(mk, "LDFLAGS +=", "-l", bundle.items[..], bundle.arena, EXP_SCOPE_ALL, EXP_KIND_LIB);
    mk.append("\nSRCS =");
    for &s in emit_res.shards {
        mk.append(" src/");
        mk.append(s.name[..]);
        mk.append(".c");
    }
    for &nsrc in bundle.copied_sources {
        if nsrc.scope == EXP_SCOPE_ALL {
            mk.push(' ');
            mk.append(clutch::path_ref_view(nsrc.val, bundle.arena));
        }
    }
    mk.append("\n\nifeq ($(OS),Windows_NT)\nTARGET_EXT = .exe\nSHARED_EXT = .dll\nSHARED_FLAGS = -shared\n");
    append_mk_scope_section(mk, EXP_SCOPE_WIN, bundle, "");
    mk.append("else ifeq ($(UNAME_S),Darwin)\nTARGET_EXT =\nSHARED_EXT = .dylib\nSHARED_FLAGS = -dynamiclib\n");
    append_mk_scope_section(mk, EXP_SCOPE_MACOS, bundle, "-lm -lpthread");
    mk.append("else\nTARGET_EXT =\nSHARED_EXT = .so\nSHARED_FLAGS = -shared\n");
    append_mk_scope_section(mk, EXP_SCOPE_LINUX, bundle, "-lm -lpthread -ldl");
    mk.append("endif\n\nOBJS = $(SRCS:.c=.o)\n\n");
    append_mk_target_rules(mk, target_name, lib_mode);
    return write_out_subfile(out_dir, "Makefile", mk[..]);
}

fn append_ccdb_entry(
    js:       u8[>..]&,
    abs_out:  const u8[:],
    cc_bin:   const u8[:],
    extra_cf: const u8[:],
    c_rel:    const u8[:],
    o_rel:    const u8[:],
    first:    bool&,
) {
    if !first { js.append(",\n"); }
    first = false;
    js.append("  {\"directory\": \"");
    clutch::append_json_escaped(js, abs_out);
    js.append("\", \"command\": \"");
    clutch::append_json_escaped(js, cc_bin);
    js.append(" -O2 -std=c11 -Iinclude");
    clutch::append_json_escaped(js, extra_cf);
    js.append(" -c ");
    clutch::append_json_escaped(js, c_rel);
    js.append(" -o ");
    clutch::append_json_escaped(js, o_rel);
    js.append("\", \"file\": \"");
    clutch::append_json_escaped(js, c_rel);
    js.append("\"}");
}

fn build_ccdb_extra_flags(bundle: const ExportNativeBundle&, out: u8[>..]&) {
    out.clear();
    for &id in bundle.copied_inc_dirs {
        out.append(" -I");
        out.append(clutch::path_ref_view(id.val, bundle.arena));
    }
    for &it in bundle.items {
        if it.kind == EXP_KIND_DEF {
            out.append(" -D");
            out.append(clutch::path_ref_view(it.val, bundle.arena));
        }
    }
}

fn append_ccdb_native_entries(
    js:       u8[>..]&,
    abs_out:  const u8[:],
    cc_bin:   const u8[:],
    extra_cf: const u8[:],
    bundle:   const ExportNativeBundle&,
    first:    bool&,
) {
    var seen_native: ExportNativeItem[>..] = [];
    var seen_arena = clutch::PathOverflowArena { .. };
    var o_rel: u8[>..] = [];
    for &nsrc in bundle.copied_sources {
        let n_rel = clutch::path_ref_view(nsrc.val, bundle.arena);
        if bundle_has_item(seen_native[..], seen_arena, EXP_SCOPE_ALL, EXP_KIND_SRC, n_rel) { continue; }
        bundle_push_item(seen_native, seen_arena, EXP_SCOPE_ALL, EXP_KIND_SRC, n_rel);
        o_rel.clear();
        let stem = if clutch::ends_with(n_rel, ".c") && n_rel.len > 2 { n_rel[..n_rel.len - 2] } else { n_rel };
        o_rel.append(stem);
        o_rel.append(".o");
        append_ccdb_entry(js, abs_out, cc_bin, extra_cf, n_rel, o_rel[..], first);
    }
}

fn write_export_compile_commands(
    out_dir:  const u8[:],
    emit_res: const clutch::EmitResult&,
    bundle:   const ExportNativeBundle&,
    cc_bin:   const u8[:],
) -> bool {
    var abs_out: u8[>..] = [];
    if !clutch_sys::abs_path(out_dir, abs_out) {
        clutch::normalize_slashes(out_dir, abs_out);
    }

    var extra_cf: u8[>..] = [];
    build_ccdb_extra_flags(bundle, extra_cf);

    var js: u8[>..] = [];
    js.append("[\n");
    var first = true;
    var c_rel: u8[>..] = [];
    var o_rel: u8[>..] = [];
    for &s in emit_res.shards {
        c_rel.clear();
        c_rel.append("src/");
        c_rel.append(s.name[..]);
        c_rel.append(".c");
        o_rel.clear();
        o_rel.append("src/");
        o_rel.append(s.name[..]);
        o_rel.append(".o");
        append_ccdb_entry(js, abs_out[..], cc_bin, extra_cf[..], c_rel[..], o_rel[..], first);
    }
    append_ccdb_native_entries(js, abs_out[..], cc_bin, extra_cf[..], bundle, first);
    js.append("\n]\n");
    return write_out_subfile(out_dir, "compile_commands.json", js[..]);
}

fn print_export_help() {
    write_stdout("Usage:\n  clutch export <file.goose> -o <out_dir> [options]\n\nExport a Goose program as a standalone multi-file C11 project with CMakeLists.txt,\nMakefile, and compile_commands.json (including local `<stem>.build` C sidecars).\n\nOptions:\n  -o <out_dir>             Output directory (required)\n  --lib <static|shared>    Emit a static or shared library target + header\n  --max-shard-mb <N>       Maximum C shard size in MB (default: 4)\n  --cc <cc>                Compiler name/path recorded in compile_commands.json\n  --no-cmake               Skip CMakeLists.txt generation\n  --no-makefile            Skip Makefile generation\n  --no-compile-commands    Skip compile_commands.json generation\n  --include <hdr.h>        Extra C header passed to goose\n  -D <MACRO>               Preprocessor macro passed to goose\n  -h, --help               Show this help message\n");
}

fn run_export_codegen(
    args:     const u8[:][:],
    src_file: const u8[:],
    out_dir:  const u8[:],
    stem:     const u8[:],
    lib_mode: const u8[:],
    tmp_c:    const u8[:],
) -> i32 {
    var g_argv: u8[>..] = [];
    push_nul_arg(g_argv, "goose");
    push_nul_arg(g_argv, "--standalone");
    push_nul_arg(g_argv, "-o");
    push_nul_arg(g_argv, tmp_c);
    if lib_mode == "static" || lib_mode == "shared" {
        var hdr_out: u8[>..] = [];
        hdr_out.append(out_dir);
        hdr_out.append("/include/");
        hdr_out.append(stem);
        hdr_out.append(".h");
        push_nul_arg(g_argv, "--header");
        push_nul_arg(g_argv, hdr_out[..]);
    }
    var seen_src = false;
    let argc = args.len;
    var i: i64 = 0;
    while i < argc {
        let a = args[i];
        if (a == "-o" || a == "--lib" || a == "--max-shard-mb" || a == "--cc") && i + 1 < args.len {
            i += 2;
        } else if a == "--no-cmake" || a == "--no-makefile" || a == "--no-compile-commands"
            || a == "--cmake" || a == "--makefile" || a == "--compile-commands" || a == "--standalone"
        {
            i++;
        } else if (a == "--include" || a == "-D" || a == "--color" || a == "--diagnostics" ||
            a == "--stdlib" || a == "--stack-reserve") && i + 1 < args.len {
            push_nul_arg(g_argv, a);
            push_nul_arg(g_argv, args[i + 1]);
            i += 2;
        } else if !clutch::starts_with(a, "-") && !seen_src {
            seen_src = true;
            i++;
        } else {
            push_nul_arg(g_argv, a);
            i++;
        }
    }
    push_nul_arg(g_argv, src_file);

    var cap: u8[>..] = [];
    let g_rc = clutch_sys::exec_argv_capture(g_argv[..], cap);
    if g_rc != 0 {
        write_stderr("clutch export: goose codegen failed:\n");
        write_stderr(cap[..]);
        let _ = delete_file(tmp_c);
    }
    return g_rc;
}

fn export_parse_and_emit(
    out_dir:      const u8[:],
    common_rt:    const u8[:],
    lib_mode:     const u8[:],
    tmp_c:        const u8[:],
    max_shard_mb: i64,
    emit_res:     clutch::EmitResult&,
) -> bool {
    var c_text: u8[>..] = [];
    if !read_file(tmp_c, c_text) {
        write_stderr("clutch export: cannot read generated C file\n");
        return false;
    }
    let _ = delete_file(tmp_c);

    var parsed = clutch::ParsedC { .. };
    if !clutch::parse_goose_c(c_text[..], parsed) {
        write_stderr("clutch export: failed to parse generated Goose C\n");
        return false;
    }

    var cfg = clutch::ClutchConfig { max_shard_mb: max_shard_mb, coalesce_kb: 64, .. };
    var canon = clutch::CanonTable { .. };
    clutch::build_canon_table(c_text[..], parsed, canon);
    var spec_canon = clutch::SpecCanonTable { .. };
    clutch::build_spec_canon_table(c_text[..], parsed, canon, spec_canon);
    var tg = clutch::TypeGraph { .. };
    clutch::build_type_graph(c_text[..], parsed, tg);
    var plan = clutch::PartitionPlan { .. };
    clutch::build_partition_plan_canon(c_text[..], parsed, spec_canon, cfg, "", "", plan);

    let emit_opts = clutch::EmitOptions {
        out_dir:               out_dir,
        src_subdir:            "src",
        header_include_rel:    "common_rt.h",
        common_rt_out_path:    common_rt,
        max_consts_shard_mb:   max_shard_mb,
        emit_files:            true,
        inject_shared_exports: lib_mode == "shared",
    };
    if !clutch::emit_split_project_with_spec(c_text[..], parsed, canon, spec_canon, tg, plan, emit_opts, emit_res) {
        write_stderr("clutch export: failed to emit split C project\n");
        return false;
    }
    return true;
}

fn warn_unresolved_native_todos(bundle: const ExportNativeBundle&) {
    guard bundle_has_scope_kind(bundle, EXP_SCOPE_ALL, EXP_KIND_TODO) else { return; }
    write_stderr("clutch export: warning: unresolved native package/sidecar items detected; check CMakeLists.txt TODO comments:\n");
    for &it in bundle.items {
        if it.scope == EXP_SCOPE_ALL && it.kind == EXP_KIND_TODO {
            write_stderr("  ");
            write_stderr(clutch::path_ref_view(it.val, bundle.arena));
            write_stderr("\n");
        }
    }
}

fn export_emit_and_write(
    src_file:     const u8[:],
    out_dir:      const u8[:],
    stem:         const u8[:],
    lib_mode:     const u8[:],
    cc_bin:       const u8[:],
    tmp_c:        const u8[:],
    max_shard_mb: i64,
    want_cmake:   bool,
    want_make:    bool,
    want_ccdb:    bool,
) -> i32 {
    var p: u8[>..] = [];
    p.append(out_dir);
    p.append("/include/common_rt.h");

    var emit_res = clutch::EmitResult { .. };
    if !export_parse_and_emit(out_dir, p[..], lib_mode, tmp_c, max_shard_mb, emit_res) {
        return 1;
    }

    var src_dir: u8[>..] = [];
    dir_of_path(src_file, src_dir);
    if src_dir.len == 0 { src_dir.append("."); }

    var ext_inc_dir: u8[>..] = [];
    ext_inc_dir.append(out_dir);
    ext_inc_dir.append("/include/ext");
    bundle_local_includes(p[..], src_dir[..], ext_inc_dir[..]);

    var bundle = ExportNativeBundle { .. };
    collect_and_bundle_native(src_file, stem, out_dir, bundle);
    warn_unresolved_native_todos(bundle);

    var safe_target: u8[>..] = [];
    sanitize_export_target_name(stem, safe_target);

    if want_cmake && !write_export_cmake(out_dir, safe_target[..], lib_mode, emit_res, bundle) {
        write_stderr("clutch export: failed to write CMakeLists.txt\n");
        return 1;
    }
    if want_make && !write_export_makefile(out_dir, safe_target[..], lib_mode, emit_res, bundle) {
        write_stderr("clutch export: failed to write Makefile\n");
        return 1;
    }
    if want_ccdb && !write_export_compile_commands(out_dir, emit_res, bundle, cc_bin) {
        write_stderr("clutch export: failed to write compile_commands.json\n");
        return 1;
    }

    p.clear();
    p.append("exported ");
    clutch::append_i64(p, emit_res.shards.len);
    p.append(" C shard(s) to ");
    p.append(out_dir);
    p.push('\n');
    write_stdout(p[..]);
    return 0;
}

fn export_passthrough_has_val(a: const u8[:]) -> bool {
    return a == "--include" || a == "-D" || a == "--color" || a == "--diagnostics" ||
        a == "--stdlib" || a == "--stack-reserve";
}

fn step_export_val_arg(
    args:         const u8[:][:],
    i:            i64&,
    out_idx:      i64&,
    lib_idx:      i64&,
    cc_idx:       i64&,
    max_shard_mb: i64&,
) -> bool {
    let a = args[i];
    if a == "-o" && i + 1 < args.len {
        out_idx = i + 1;
        i += 2;
        return true;
    }
    if a == "--lib" && i + 1 < args.len {
        lib_idx = i + 1;
        i += 2;
        return true;
    }
    if a == "--cc" && i + 1 < args.len {
        cc_idx = i + 1;
        i += 2;
        return true;
    }
    if a == "--max-shard-mb" && i + 1 < args.len {
        let n, ok = clutch::parse_i64(args[i + 1]);
        if ok && n > 0 { max_shard_mb = n; }
        i += 2;
        return true;
    }
    return false;
}

fn step_export_arg(
    args:         const u8[:][:],
    i:            i64&,
    out_idx:      i64&,
    lib_idx:      i64&,
    cc_idx:       i64&,
    src_idx:      i64&,
    want_cmake:   bool&,
    want_make:    bool&,
    want_ccdb:    bool&,
    max_shard_mb: i64&,
) {
    if step_export_val_arg(args, i, out_idx, lib_idx, cc_idx, max_shard_mb) {
        return;
    }
    let a = args[i];
    if a == "--no-cmake" {
        want_cmake = false;
        i++;
    } else if a == "--no-makefile" {
        want_make = false;
        i++;
    } else if a == "--no-compile-commands" {
        want_ccdb = false;
        i++;
    } else if export_passthrough_has_val(a) && i + 1 < args.len {
        i += 2;
    } else if !clutch::starts_with(a, "-") && src_idx < 0 {
        src_idx = i;
        i++;
    } else {
        i++;
    }
}

fn cmd_export(args: const u8[:][:]) -> i32 {
    for hi in args.len {
        if args[hi] == "--" { break; }
        if args[hi] == "--help" || args[hi] == "-h" {
            print_export_help();
            return 0;
        }
    }
    var src_idx: i64 = -1;
    var out_idx: i64 = -1;
    var lib_idx: i64 = -1;
    var cc_idx:  i64 = -1;
    var want_cmake = true;
    var want_make = true;
    var want_ccdb = true;
    var max_shard_mb: i64 = 4;

    let argc = args.len;
    var i: i64 = 0;
    while i < argc {
        step_export_arg(
            args, i, out_idx, lib_idx, cc_idx, src_idx,
            want_cmake, want_make, want_ccdb, max_shard_mb,
        );
    }

    if src_idx < 0 || src_idx >= args.len || out_idx < 0 || out_idx >= args.len {
        write_stderr("usage: clutch export <file.goose> -o <out_dir> [--lib static|shared] [--max-shard-mb N] [--cc <cc>] [--include hdr.h] [-D MACRO]\n");
        return 2;
    }
    let src_file = args[src_idx];
    let out_dir = args[out_idx];
    let lib_mode: const u8[:] = if lib_idx >= 0 && lib_idx < args.len { args[lib_idx] } else { "" };
    let cc_bin:   const u8[:] = if cc_idx >= 0 && cc_idx < args.len { args[cc_idx] } else { "cc" };
    if src_file.len == 0 || out_dir.len == 0 {
        write_stderr("usage: clutch export <file.goose> -o <out_dir> [--lib static|shared] [--max-shard-mb N] [--cc <cc>] [--include hdr.h] [-D MACRO]\n");
        return 2;
    }
    if lib_mode.len > 0 && lib_mode != "static" && lib_mode != "shared" {
        write_stderr("clutch export: --lib must be 'static' or 'shared' (got '");
        write_stderr(lib_mode);
        write_stderr("')\n");
        return 2;
    }

    var p: u8[>..] = [];
    p.append(out_dir);
    p.append("/include");
    let ok_inc = clutch_sys::mkdir_p(p[..]);
    p.clear();
    p.append(out_dir);
    p.append("/src");
    if !ok_inc || !clutch_sys::mkdir_p(p[..]) {
        write_stderr("clutch export: cannot create output directories\n");
        return 1;
    }

    let stem = path_stem_slice(src_file);
    p.clear();
    p.append(out_dir);
    p.append("/.clutch_export_tmp.c");

    let g_rc = run_export_codegen(args, src_file, out_dir, stem, lib_mode, p[..]);
    if g_rc != 0 { return g_rc; }

    return export_emit_and_write(
        src_file,
        out_dir,
        stem,
        lib_mode,
        cc_bin,
        p[..],
        max_shard_mb,
        want_cmake,
        want_make,
        want_ccdb,
    );
}
