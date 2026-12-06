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

fn find_nearby_build_sidecars(src_file: const u8[:], out_list: u8[>..]&) {
    out_list.clear();
    var dir: u8[>..] = [];
    dir_of_path(src_file, dir);
    if dir.len == 0 { dir.append("."); }
    var entries: u8[>..] = [];
    if list_dir(dir[..], entries) {
        var rem: const u8[:] = entries[..];
        while rem.len > 0 {
            let nm, rest = clutch::take_next_line(rem);
            rem = rest;
            if clutch::ends_with(nm, ".build") {
                out_list.append(dir[..]);
                out_list.push('/');
                out_list.append(nm);
                out_list.push('\n');
            }
        }
    }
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

// Copies local `#include "..."` files from `common_rt.h` into `<out_dir>/include/ext/` and rewrites include paths.
fn bundle_local_includes(
    common_rt_path: const u8[:],
    tmp_c_dir:      const u8[:],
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
                src_p.append(tmp_c_dir);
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

fn write_export_cmake(
    out_dir:        const u8[:],
    target_name:    const u8[:],
    lib_mode:       const u8[:],
    emit_res:       const clutch::EmitResult&,
    native_warning: const u8[:],
) -> bool {
    var cm: u8[>..] = [];
    cm.append("cmake_minimum_required(VERSION 3.16)\nproject(");
    cm.append(target_name);
    cm.append(" C)\nset(CMAKE_C_STANDARD 11)\nset(CMAKE_C_STANDARD_REQUIRED ON)\n\nset(CLUTCH_SOURCES\n");
    for &s in emit_res.shards {
        cm.append("  src/");
        cm.append(s.name[..]);
        cm.append(".c\n");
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
    cm.append(" PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/include)\nif(UNIX AND NOT APPLE)\n  target_link_libraries(");
    cm.append(target_name);
    cm.append(" PRIVATE m pthread dl)\nelseif(APPLE)\n  target_link_libraries(");
    cm.append(target_name);
    cm.append(" PRIVATE m pthread)\nendif()\n");
    if native_warning.len > 0 {
        cm.append("\n# TODO: link native packages detected during export:\n");
        var rem: const u8[:] = native_warning;
        while rem.len > 0 {
            let l, rest = clutch::take_next_line(rem);
            rem = rest;
            if l.len > 0 {
                cm.append("#   ");
                cm.append(l);
                cm.push('\n');
            }
        }
        cm.append("# target_link_libraries(");
        cm.append(target_name);
        cm.append(" PRIVATE <your_native_libs>)\n");
    }
    return write_out_subfile(out_dir, "CMakeLists.txt", cm[..]);
}

fn write_export_makefile(
    out_dir:     const u8[:],
    target_name: const u8[:],
    lib_mode:    const u8[:],
    emit_res:    const clutch::EmitResult&,
) -> bool {
    var mk: u8[>..] = [];
    mk.append("CC ?= cc\nCFLAGS ?= -O2 -std=c11 -Iinclude");
    if lib_mode == "shared" { mk.append(" -fPIC"); }
    mk.append("\nLDFLAGS ?=\n\nSRCS =");
    for &s in emit_res.shards {
        mk.append(" src/");
        mk.append(s.name[..]);
        mk.append(".c");
    }
    mk.append("\nOBJS = $(SRCS:.c=.o)\n\n");
    if lib_mode == "shared" {
        mk.append("UNAME_S := $(shell uname -s)\nifeq ($(UNAME_S),Darwin)\nTARGET = lib");
        mk.append(target_name);
        mk.append(".dylib\nSHARED_FLAGS = -dynamiclib\nelse\nTARGET = lib");
        mk.append(target_name);
        mk.append(".so\nSHARED_FLAGS = -shared\nendif\n\n$(TARGET): $(OBJS)\n\t$(CC) $(SHARED_FLAGS) -o $@ $(OBJS) $(LDFLAGS)\n");
    } else if lib_mode == "static" {
        mk.append("TARGET = lib");
        mk.append(target_name);
        mk.append(".a\n\n$(TARGET): $(OBJS)\n\t$(AR) rcs $@ $(OBJS)\n");
    } else {
        mk.append("TARGET = ");
        mk.append(target_name);
        mk.append("\n\n$(TARGET): $(OBJS)\n\t$(CC) -o $@ $(OBJS) $(LDFLAGS)\n");
    }
    mk.append("\nsrc/%.o: src/%.c include/common_rt.h\n\t$(CC) $(CFLAGS) -c $< -o $@\n\nclean:\n\trm -f $(OBJS) $(TARGET)\n");
    return write_out_subfile(out_dir, "Makefile", mk[..]);
}

fn write_export_compile_commands(out_dir: const u8[:], emit_res: const clutch::EmitResult&) -> bool {
    var abs_out: u8[>..] = [];
    if !clutch_sys::abs_path(out_dir, abs_out) {
        clutch::normalize_slashes(out_dir, abs_out);
    }
    var js: u8[>..] = [];
    js.append("[\n");
    for i in emit_res.shards.len {
        let s .= emit_res.shards[i];
        js.append("  {\"directory\": \"");
        clutch::append_json_escaped(js, abs_out[..]);
        js.append("\", \"command\": \"cc -O2 -std=c11 -Iinclude -c src/");
        clutch::append_json_escaped(js, s.name[..]);
        js.append(".c -o src/");
        clutch::append_json_escaped(js, s.name[..]);
        js.append(".o\", \"file\": \"src/");
        clutch::append_json_escaped(js, s.name[..]);
        js.append(".c\"}");
        if i + 1 < emit_res.shards.len { js.push(','); }
        js.push('\n');
    }
    js.append("]\n");
    return write_out_subfile(out_dir, "compile_commands.json", js[..]);
}

fn print_export_help() {
    write_stdout("Usage:\n  clutch export <file.goose> -o <out_dir> [options]\n\nExport a Goose program as a standalone multi-file C11 project with CMakeLists.txt,\nMakefile, and compile_commands.json.\n\nOptions:\n  -o <out_dir>             Output directory (required)\n  --lib <static|shared>    Emit a static or shared library target + header\n  --max-shard-mb <N>       Maximum C shard size in MB (default: 4)\n  --no-cmake               Skip CMakeLists.txt generation\n  --no-makefile            Skip Makefile generation\n  --no-compile-commands    Skip compile_commands.json generation\n  --include <hdr.h>        Extra C header passed to goose\n  -D <MACRO>               Preprocessor macro passed to goose\n  -h, --help               Show this help message\n");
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
        if (a == "-o" || a == "--lib" || a == "--max-shard-mb") && i + 1 < args.len {
            i += 2;
        } else if a == "--no-cmake" || a == "--no-makefile" || a == "--no-compile-commands"
            || a == "--cmake" || a == "--makefile" || a == "--compile-commands" || a == "--standalone"
        {
            i++;
        } else if (a == "--include" || a == "-D") && i + 1 < args.len {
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
    var tg = clutch::TypeGraph { .. };
    clutch::build_type_graph(c_text[..], parsed, tg);
    var plan = clutch::PartitionPlan { .. };
    clutch::build_partition_plan(c_text[..], parsed, cfg, "", "", plan);

    let emit_opts = clutch::EmitOptions {
        out_dir:               out_dir,
        src_subdir:            "src",
        header_include_rel:    "common_rt.h",
        common_rt_out_path:    common_rt,
        max_consts_shard_mb:   max_shard_mb,
        emit_files:            true,
        inject_shared_exports: lib_mode == "shared",
    };
    if !clutch::emit_split_project(c_text[..], parsed, canon, tg, plan, emit_opts, emit_res) {
        write_stderr("clutch export: failed to emit split C project\n");
        return false;
    }
    return true;
}

fn export_emit_and_write(
    src_file:     const u8[:],
    out_dir:      const u8[:],
    stem:         const u8[:],
    lib_mode:     const u8[:],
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

    var ext_inc_dir: u8[>..] = [];
    ext_inc_dir.append(out_dir);
    ext_inc_dir.append("/include/ext");
    bundle_local_includes(p[..], out_dir, ext_inc_dir[..]);

    find_nearby_build_sidecars(src_file, p);
    if p.len > 0 {
        write_stderr("clutch export: warning: native .build sidecar(s) detected beside source; link native sources/libs manually in CMakeLists.txt:\n");
        write_stderr(p[..]);
    }

    if want_cmake && !write_export_cmake(out_dir, stem, lib_mode, emit_res, p[..]) {
        write_stderr("clutch export: failed to write CMakeLists.txt\n");
        return 1;
    }
    if want_make && !write_export_makefile(out_dir, stem, lib_mode, emit_res) {
        write_stderr("clutch export: failed to write Makefile\n");
        return 1;
    }
    if want_ccdb && !write_export_compile_commands(out_dir, emit_res) {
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
    var want_cmake = true;
    var want_make = true;
    var want_ccdb = true;
    var max_shard_mb: i64 = 4;

    let argc = args.len;
    var i: i64 = 0;
    while i < argc {
        let a = args[i];
        if a == "-o" && i + 1 < args.len {
            out_idx = i + 1;
            i += 2;
        } else if a == "--lib" && i + 1 < args.len {
            lib_idx = i + 1;
            i += 2;
        } else if a == "--max-shard-mb" && i + 1 < args.len {
            let n, ok = clutch::parse_i64(args[i + 1]);
            if ok && n > 0 { max_shard_mb = n; }
            i += 2;
        } else if a == "--no-cmake" {
            want_cmake = false;
            i++;
        } else if a == "--no-makefile" {
            want_make = false;
            i++;
        } else if a == "--no-compile-commands" {
            want_ccdb = false;
            i++;
        } else if (a == "--include" || a == "-D") && i + 1 < args.len {
            i += 2;
        } else if !clutch::starts_with(a, "-") && src_idx < 0 {
            src_idx = i;
            i++;
        } else {
            i++;
        }
    }

    if src_idx < 0 || src_idx >= args.len || out_idx < 0 || out_idx >= args.len {
        write_stderr("usage: clutch export <file.goose> -o <out_dir> [--lib static|shared] [--max-shard-mb N] [--include hdr.h] [-D MACRO]\n");
        return 2;
    }
    let src_file = args[src_idx];
    let out_dir = args[out_idx];
    let lib_mode: const u8[:] = if lib_idx >= 0 && lib_idx < args.len { args[lib_idx] } else { "" };
    if src_file.len == 0 || out_dir.len == 0 {
        write_stderr("usage: clutch export <file.goose> -o <out_dir> [--lib static|shared] [--max-shard-mb N] [--include hdr.h] [-D MACRO]\n");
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
        p[..],
        max_shard_mb,
        want_cmake,
        want_make,
        want_ccdb,
    );
}
