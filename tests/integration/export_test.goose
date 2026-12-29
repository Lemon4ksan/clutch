// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// End-to-end integration tests for `clutch export` (executable, static lib, shared lib).
//
// RUN: goose build -o %t.exe %s
// RUN: %t.exe
import std;
import os;
import goose_core from "github.com/Lemon4ksan/goose-core@v0.1.0";
import toml from "github.com/Lemon4ksan/goose-toml@v0.1.0";
import cli from "github.com/Lemon4ksan/goose-cli@v0.1.0";
import clutch_cli from "../..";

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

    // 4. Export project with `<stem>.build` native C sidecar, headers, defines, and compile+run it.
    let nat_dir = "build/it_export/nat_proj";
    let _ = clutch_sys::remove_tree(nat_dir);
    assert(clutch_sys::mkdir_p("build/it_export/nat_proj/nat_inc"));
    assert(clutch_sys::mkdir_p("build/it_export/nat_proj/nat_src"));
    assert(write_file("build/it_export/nat_proj/nat_inc/nat_math.h", "#define NAT_BONUS 10\nint nat_mul_bonus(int x);\n"));
    assert(write_file("build/it_export/nat_proj/nat_src/nat_helper.h", "#define NAT_HELPER_VAL 5\n"));
    assert(write_file(
        "build/it_export/nat_proj/nat_src/nat_add.c",
        "#include \"nat_helper.h\"\n#include \"nat_math.h\"\n\nint nat_mul_bonus(int x) {\n    return (x * NAT_MULT) + NAT_HELPER_VAL + NAT_BONUS;\n}\n",
    ));
    assert(write_file(
        "build/it_export/nat_proj/nat_app.build",
        "// Native sidecar test\nc_sources = [\"nat_src/nat_add.c\"];\nc_include = [\"nat_inc\"];\nc_defines = [\"NAT_MULT=3\"];\nc_libs_linux = [\"m\"];\nc_libs_macos = [\"m\"];\n",
    ));
    assert(write_file(
        "build/it_export/nat_proj/nat_app.goose",
        "import std;\n\nextern fn nat_mul_bonus(x: i32) -> i32;\n\nfn main() {\n    print(\"NAT=\", nat_mul_bonus(7), \"\\n\");\n}\n",
    ));

    let _ = clutch_sys::remove_tree("build/it_export/nat_out");
    var a4: u8[>..] = [];
    push_arg(a4, bin_p[..]);
    push_arg(a4, "export");
    push_arg(a4, "build/it_export/nat_proj/nat_app.goose");
    push_arg(a4, "--cc");
    push_arg(a4, "gcc");
    push_arg(a4, "-o");
    push_arg(a4, "build/it_export/nat_out");
    run_ok(a4[..], out);

    assert(file_exists("build/it_export/nat_out/native/nat_src/nat_add.c"));
    assert(file_exists("build/it_export/nat_out/native/nat_src/nat_helper.h"));
    assert(file_exists("build/it_export/nat_out/include/native/nat_inc/nat_math.h"));

    var nat_cm: u8[>..] = [];
    assert(read_file("build/it_export/nat_out/CMakeLists.txt", nat_cm));
    assert(clutch::index_of(nat_cm[..], "native/nat_src/nat_add.c") >= 0);
    assert(clutch::index_of(nat_cm[..], "NAT_MULT=3") >= 0);
    assert(clutch::index_of(nat_cm[..], "include/native/nat_inc") >= 0);
    assert(clutch::index_of(nat_cm[..], "# TODO:") < 0);

    var nat_mk: u8[>..] = [];
    assert(read_file("build/it_export/nat_out/Makefile", nat_mk));
    assert(clutch::index_of(nat_mk[..], "native/nat_src/nat_add.c") >= 0);
    assert(clutch::index_of(nat_mk[..], "-DNAT_MULT=3") >= 0);
    assert(clutch::index_of(nat_mk[..], "-lm -lpthread") >= 0);

    var nat_ccdb: u8[>..] = [];
    assert(read_file("build/it_export/nat_out/compile_commands.json", nat_ccdb));
    assert(clutch::index_of(nat_ccdb[..], "native/nat_src/nat_add.c") >= 0);
    assert(clutch::index_of(nat_ccdb[..], "\"gcc -O2 -std=c11") >= 0);

    var nat_bin: u8[>..] = [];
    nat_bin.append("build/it_export/nat_bin");
    nat_bin.append(exe_ext);
    var cc_nat: u8[>..] = [];
    push_arg(cc_nat, "gcc");
    push_arg(cc_nat, "-std=c11");
    push_arg(cc_nat, "-O0");
    push_arg(cc_nat, "-Ibuild/it_export/nat_out/include");
    push_arg(cc_nat, "-Ibuild/it_export/nat_out/include/native/nat_inc");
    push_arg(cc_nat, "-DNAT_MULT=3");
    collect_src_c_files("build/it_export/nat_out/src", cc_nat);
    push_arg(cc_nat, "build/it_export/nat_out/native/nat_src/nat_add.c");
    push_arg(cc_nat, "-o");
    push_arg(cc_nat, nat_bin[..]);
    if clutch_sys::host_os() != 1 {
        push_arg(cc_nat, "-lm");
        push_arg(cc_nat, "-lpthread");
    }
    run_ok(cc_nat[..], out);

    var r_nat: u8[>..] = [];
    push_arg(r_nat, nat_bin[..]);
    run_ok(r_nat[..], out);
    assert(clutch::index_of(out[..], "NAT=36") >= 0);

    // 5. Export space-named target and space-containing native sidecar paths.
    let sp_dir = "build/it_export/sp proj";
    let _ = clutch_sys::remove_tree(sp_dir);
    assert(clutch_sys::mkdir_p("build/it_export/sp proj/my inc"));
    assert(clutch_sys::mkdir_p("build/it_export/sp proj/nat src"));
    assert(write_file("build/it_export/sp proj/my inc/helper.h", "int sp_helper(int x);\n"));
    assert(write_file("build/it_export/sp proj/nat src/my helper.c", "#include \"helper.h\"\nint sp_helper(int x) { return x + 1; }\n"));
    assert(write_file(
        "build/it_export/sp proj/my space app.build",
        "c_sources = [\"nat src/my helper.c\"];\nc_include = [\"my inc\"];\n",
    ));
    assert(write_file(
        "build/it_export/sp proj/my space app.goose",
        "import std;\nextern fn sp_helper(x: i32) -> i32;\nfn main() { assert(sp_helper(4) == 5); }\n",
    ));

    let sp_out = "build/it_export/sp out";
    let _ = clutch_sys::remove_tree(sp_out);
    var a5: u8[>..] = [];
    push_arg(a5, bin_p[..]);
    push_arg(a5, "export");
    push_arg(a5, "build/it_export/sp proj/my space app.goose");
    push_arg(a5, "-o");
    push_arg(a5, sp_out);
    run_ok(a5[..], out);

    var sp_cm: u8[>..] = [];
    assert(read_file("build/it_export/sp out/CMakeLists.txt", sp_cm));
    assert(clutch::index_of(sp_cm[..], "project(my_space_app C)") >= 0);
    assert(clutch::index_of(sp_cm[..], "add_executable(my_space_app ") >= 0);
    assert(clutch::index_of(sp_cm[..], "\"native/nat src/my helper.c\"") >= 0);
    assert(clutch::index_of(sp_cm[..], "\"${CMAKE_CURRENT_SOURCE_DIR}/include/native/my inc\"") >= 0);

    var sp_mk: u8[>..] = [];
    assert(read_file("build/it_export/sp out/Makefile", sp_mk));
    assert(clutch::index_of(sp_mk[..], "ifeq ($(OS),Windows_NT)") >= 0);
    assert(clutch::index_of(sp_mk[..], "CC = gcc") >= 0);
    assert(clutch::index_of(sp_mk[..], "-I\"include/native/my inc\"") >= 0);
    assert(clutch::index_of(sp_mk[..], "TARGET = my_space_app$(TARGET_EXT)") >= 0);

    write_stdout("export_test: ok\n");
}
