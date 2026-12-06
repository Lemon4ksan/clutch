// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// End-to-end integration tests for `clutch export` (executable, static lib, shared lib).
import std;
import os;
import cli from "../..";

fn push_arg(argv: u8[>..]&, s: const u8[:]) {
    argv.append(s);
    argv.push(0);
}

fn clutch_bin_path(out: u8[>..]&) {
    out.clear();
    if clutch_sys::host_os() == 1 {
        let _ = clutch_sys::abs_path("bin/clutch.exe", out);
    } else {
        let _ = clutch_sys::abs_path("bin/clutch", out);
    }
    assert(file_exists(out[..]));
}

fn run_ok(argv: const u8[:], out: u8[>..]&) {
    out.clear();
    let rc = clutch_sys::exec_argv_capture(argv, out);
    if rc != 0 {
        write_stdout("export cmd failed:\n");
        write_stdout(out[..]);
        write_stdout("\n");
    }
    assert(rc == 0);
}

fn collect_src_c_files(dir: const u8[:], out_argv: u8[>..]&) {
    var files: u8[>..] = [];
    assert(clutch_sys::walk_files(dir, files));
    var rem: const u8[:] = files[..];
    while rem.len > 0 {
        let line, rest = clutch::take_next_line(rem);
        rem = rest;
        guard line.len > 2 && line[line.len - 2] == '.' && line[line.len - 1] == 'c' else { continue; }
        var full: u8[>..] = [];
        full.append(dir);
        full.push('/');
        full.append(line);
        push_arg(out_argv, full[..]);
    }
}

fn main() {
    var bin_p: u8[>..] = [];
    clutch_bin_path(bin_p);
    let _ = clutch_sys::mkdir_p("build/it_export");
    let exe_ext = if clutch_sys::host_os() == 1 { ".exe" } else { "" };

    // 1. Export executable project and compile directly with gcc (no goose needed!)
    var a1: u8[>..] = [];
    push_arg(a1, bin_p[..]);
    push_arg(a1, "export");
    push_arg(a1, "tests/integration/fixtures/multi_features.goose");
    push_arg(a1, "-o");
    push_arg(a1, "build/it_export/app_c");
    var out: u8[>..] = [];
    run_ok(a1[..], out);

    assert(file_exists("build/it_export/app_c/CMakeLists.txt"));
    assert(file_exists("build/it_export/app_c/Makefile"));
    assert(file_exists("build/it_export/app_c/compile_commands.json"));
    assert(file_exists("build/it_export/app_c/include/common_rt.h"));
    assert(file_exists("build/it_export/app_c/src/gs_runtime.c"));
    assert(file_exists("build/it_export/app_c/src/gs_entry.c"));

    var app_bin: u8[>..] = [];
    app_bin.append("build/it_export/app_from_c");
    app_bin.append(exe_ext);
    var cc_app: u8[>..] = [];
    push_arg(cc_app, "gcc");
    push_arg(cc_app, "-std=c11");
    push_arg(cc_app, "-O0");
    push_arg(cc_app, "-Ibuild/it_export/app_c/include");
    collect_src_c_files("build/it_export/app_c/src", cc_app);
    push_arg(cc_app, "-o");
    push_arg(cc_app, app_bin[..]);
    if clutch_sys::host_os() != 1 {
        push_arg(cc_app, "-lm");
        push_arg(cc_app, "-lpthread");
    }
    run_ok(cc_app[..], out);

    var r_app: u8[>..] = [];
    push_arg(r_app, app_bin[..]);
    run_ok(r_app[..], out);
    assert(clutch::index_of(out[..], "dep_a_ok sum=55 found=21 gi=33 gu=9 g1=15 g2=22 tw=42") >= 0);

    // 2. Export static library (`--lib static`) and verify gs_entry.c has goose_init (no main) and CMake has STATIC
    var a2: u8[>..] = [];
    push_arg(a2, bin_p[..]);
    push_arg(a2, "export");
    push_arg(a2, "tests/integration/fixtures/shared_lib.goose");
    push_arg(a2, "--lib");
    push_arg(a2, "static");
    push_arg(a2, "-o");
    push_arg(a2, "build/it_export/lib_static");
    run_ok(a2[..], out);
    assert(file_exists("build/it_export/lib_static/include/shared_lib.h"));
    var entry_s: u8[>..] = [];
    if read_file("build/it_export/lib_static/src/gs_entry.c", entry_s) {
        assert(clutch::index_of(entry_s[..], "int main(") < 0);
        assert(clutch::index_of(entry_s[..], "goose_init") >= 0);
    }
    var cmake_s: u8[>..] = [];
    assert(read_file("build/it_export/lib_static/CMakeLists.txt", cmake_s));
    assert(clutch::index_of(cmake_s[..], "add_library(shared_lib STATIC") >= 0);

    // Compile exported static C sources directly with host.c!
    var host_static: u8[>..] = [];
    host_static.append("build/it_export/host_static");
    host_static.append(exe_ext);
    var cc_st: u8[>..] = [];
    push_arg(cc_st, "gcc");
    push_arg(cc_st, "-std=c11");
    push_arg(cc_st, "-O0");
    push_arg(cc_st, "-Ibuild/it_export/lib_static/include");
    collect_src_c_files("build/it_export/lib_static/src", cc_st);
    push_arg(cc_st, "tests/integration/fixtures/host.c");
    push_arg(cc_st, "-o");
    push_arg(cc_st, host_static[..]);
    if clutch_sys::host_os() != 1 {
        push_arg(cc_st, "-lm");
        push_arg(cc_st, "-lpthread");
    }
    run_ok(cc_st[..], out);

    var r_st: u8[>..] = [];
    push_arg(r_st, host_static[..]);
    run_ok(r_st[..], out);
    assert(clutch::index_of(out[..], "host: add=42 mul=42") >= 0);

    // 3. Export shared library (`--lib shared`) and verify SHARED in CMakeLists.txt
    var a3: u8[>..] = [];
    push_arg(a3, bin_p[..]);
    push_arg(a3, "export");
    push_arg(a3, "tests/integration/fixtures/shared_lib.goose");
    push_arg(a3, "--lib");
    push_arg(a3, "shared");
    push_arg(a3, "-o");
    push_arg(a3, "build/it_export/lib_shared");
    run_ok(a3[..], out);
    var cmake_sh: u8[>..] = [];
    assert(read_file("build/it_export/lib_shared/CMakeLists.txt", cmake_sh));
    assert(clutch::index_of(cmake_sh[..], "add_library(shared_lib SHARED") >= 0);

    write_stdout("export_test: ok\n");
}
