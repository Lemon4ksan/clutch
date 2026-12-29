// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// End-to-end parity, caching, cross-test reuse, and shared-library integration tests.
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

fn default_test_cc() -> const u8[:] {
    return "gcc";
}

fn run_cmd_expect_ok(argv: const u8[:], out: u8[>..]&) {
    out.clear();
    let rc = clutch_sys::exec_argv_capture(argv, out);
    if rc != 0 {
        write_stdout("command failed:\n");
        write_stdout(out[..]);
        write_stdout("\n");
    }
    assert(rc == 0);
}

fn test_multi_features_parity_and_warm_cache() {
    var bin_p: u8[>..] = [];
    clutch_bin_path(bin_p);
    let _ = clutch_sys::mkdir_p("build/it_parity");
    let ext = if clutch_sys::host_os() == 1 { ".exe" } else { "" };

    var ref_exe: u8[>..] = [];
    ref_exe.append("build/it_parity/ref_multi");
    ref_exe.append(ext);
    var cl_exe: u8[>..] = [];
    cl_exe.append("build/it_parity/clutch_multi");
    cl_exe.append(ext);

    // 1. Reference goose build
    var argv: u8[>..] = [];
    push_arg(argv, "goose");
    push_arg(argv, "build");
    push_arg(argv, "--cc");
    push_arg(argv, default_test_cc());
    push_arg(argv, "-O0");
    push_arg(argv, "-o");
    push_arg(argv, ref_exe[..]);
    push_arg(argv, "tests/integration/fixtures/multi_features.goose");
    var build_out: u8[>..] = [];
    run_cmd_expect_ok(argv[..], build_out);

    var ref_run_argv: u8[>..] = [];
    push_arg(ref_run_argv, ref_exe[..]);
    var ref_stdout: u8[>..] = [];
    run_cmd_expect_ok(ref_run_argv[..], ref_stdout);
    assert(clutch::index_of(ref_stdout[..], "dep_a_ok sum=55 found=21 gi=33 gu=9 g1=15 g2=22 tw=42") >= 0);

    // 2. Cold clutch build
    var c_argv: u8[>..] = [];
    push_arg(c_argv, bin_p[..]);
    push_arg(c_argv, "build");
    push_arg(c_argv, "--cc");
    push_arg(c_argv, default_test_cc());
    push_arg(c_argv, "--no-cache");
    push_arg(c_argv, "--report");
    push_arg(c_argv, "build/it_parity/last_build.json");
    push_arg(c_argv, "-O0");
    push_arg(c_argv, "-o");
    push_arg(c_argv, cl_exe[..]);
    push_arg(c_argv, "tests/integration/fixtures/multi_features.goose");
    run_cmd_expect_ok(c_argv[..], build_out);

    var cl_run_argv: u8[>..] = [];
    push_arg(cl_run_argv, cl_exe[..]);
    var cl_stdout: u8[>..] = [];
    run_cmd_expect_ok(cl_run_argv[..], cl_stdout);
    assert(cl_stdout[..] == ref_stdout[..]);

    // 3. Warm clutch build (cache enabled -> second run must record hits)
    var w1_argv: u8[>..] = [];
    push_arg(w1_argv, bin_p[..]);
    push_arg(w1_argv, "build");
    push_arg(w1_argv, "--cc");
    push_arg(w1_argv, default_test_cc());
    push_arg(w1_argv, "--report");
    push_arg(w1_argv, "build/it_parity/last_build.json");
    push_arg(w1_argv, "-O0");
    push_arg(w1_argv, "-o");
    push_arg(w1_argv, cl_exe[..]);
    push_arg(w1_argv, "tests/integration/fixtures/multi_features.goose");
    run_cmd_expect_ok(w1_argv[..], build_out);
    run_cmd_expect_ok(w1_argv[..], build_out);

    var last_json: u8[>..] = [];
    assert(read_file("build/it_parity/last_build.json", last_json));
    assert(clutch::index_of(last_json[..], "\"hits\": 0") < 0);
    assert(clutch::index_of(last_json[..], "\"misses\": 0") >= 0);

    // 4. Debug build parity (-g)
    var dbg_exe: u8[>..] = [];
    dbg_exe.append("build/it_parity/clutch_multi_dbg");
    dbg_exe.append(ext);
    var d_argv: u8[>..] = [];
    push_arg(d_argv, bin_p[..]);
    push_arg(d_argv, "build");
    push_arg(d_argv, "--cc");
    push_arg(d_argv, default_test_cc());
    push_arg(d_argv, "--report");
    push_arg(d_argv, "build/it_parity/last_build.json");
    push_arg(d_argv, "-O0");
    push_arg(d_argv, "-g");
    push_arg(d_argv, "-o");
    push_arg(d_argv, dbg_exe[..]);
    push_arg(d_argv, "tests/integration/fixtures/multi_features.goose");
    run_cmd_expect_ok(d_argv[..], build_out);

    var dbg_run_argv: u8[>..] = [];
    push_arg(dbg_run_argv, dbg_exe[..]);
    var dbg_stdout: u8[>..] = [];
    run_cmd_expect_ok(dbg_run_argv[..], dbg_stdout);
    assert(dbg_stdout[..] == ref_stdout[..]);
}

fn test_cross_test_goose_cc_passthrough() {
    var bin_p: u8[>..] = [];
    clutch_bin_path(bin_p);
    let _ = clutch_sys::mkdir_p("build/it_cross");
    let cross_cache = "build/it_cross/cache";
    if is_dir(cross_cache) {
        let _ = clutch_sys::remove_tree(cross_cache);
    }
    let ext = if clutch_sys::host_os() == 1 { ".exe" } else { "" };

    var exe1: u8[>..] = [];
    exe1.append("build/it_cross/ct1");
    exe1.append(ext);
    var exe2: u8[>..] = [];
    exe2.append("build/it_cross/ct2");
    exe2.append(ext);

    let _ = clutch_sys::setenv("CLUTCH_REAL_CC", default_test_cc());
    let _ = clutch_sys::setenv("CLUTCH_OPT", "O0");
    let _ = clutch_sys::setenv("CLUTCH_CACHE_DIR", cross_cache);
    let _ = clutch_sys::setenv("CLUTCH_COALESCE_KB", "0");

    // Compile cross_test_1 via `goose build --cc <clutch>` into a fresh cache
    var a1: u8[>..] = [];
    push_arg(a1, "goose");
    push_arg(a1, "build");
    push_arg(a1, "--cc");
    push_arg(a1, bin_p[..]);
    push_arg(a1, "-O0");
    push_arg(a1, "-o");
    push_arg(a1, exe1[..]);
    push_arg(a1, "tests/integration/fixtures/cross_test_1.goose");
    var out: u8[>..] = [];
    run_cmd_expect_ok(a1[..], out);

    // Compile cross_test_2 via `goose build --cc <clutch>` -> dep_a and dep_gl shards must hit the fresh cache!
    var a2: u8[>..] = [];
    push_arg(a2, "goose");
    push_arg(a2, "build");
    push_arg(a2, "--cc");
    push_arg(a2, bin_p[..]);
    push_arg(a2, "-O0");
    push_arg(a2, "-o");
    push_arg(a2, exe2[..]);
    push_arg(a2, "tests/integration/fixtures/cross_test_2.goose");
    run_cmd_expect_ok(a2[..], out);

    let _ = clutch_sys::setenv("CLUTCH_REAL_CC", "");
    let _ = clutch_sys::setenv("CLUTCH_OPT", "");
    let _ = clutch_sys::setenv("CLUTCH_CACHE_DIR", "");
    let _ = clutch_sys::setenv("CLUTCH_COALESCE_KB", "");

    var r1: u8[>..] = [];
    push_arg(r1, exe1[..]);
    var s1: u8[>..] = [];
    run_cmd_expect_ok(r1[..], s1);
    assert(clutch::index_of(s1[..], "ct1:15:dep_a_ok:gl=3:l=100") >= 0);

    var r2: u8[>..] = [];
    push_arg(r2, exe2[..]);
    var s2: u8[>..] = [];
    run_cmd_expect_ok(r2[..], s2);
    assert(clutch::index_of(s2[..], "ct2:36:dep_a_ok:gl=7:l=500") >= 0);

    var last_json: u8[>..] = [];
    assert(read_file(".clutch-last-build.json", last_json));
    // Both dep_a and dep_gl (which uses GS_GL) must be reused across tests with different gs_globals_t.
    assert(clutch::index_of(last_json[..], "\"hits\": 0") < 0);
    assert(clutch::index_of(last_json[..], "\"shard\":\"dep_gl\"") >= 0);
    let gl_pos = clutch::index_of(last_json[..], "\"shard\":\"dep_gl\"");
    if gl_pos >= 0 && gl_pos < last_json.len {
        let nl_rel = clutch::index_of_byte(last_json[gl_pos..], '\n');
        let line_end = if nl_rel >= 0 { gl_pos + nl_rel } else { last_json.len };
        assert(clutch::index_of(last_json[gl_pos..line_end], "\"cache_hit\":true") >= 0);
    }
}

fn test_shared_library_and_c_host() {
    var bin_p: u8[>..] = [];
    clutch_bin_path(bin_p);
    let _ = clutch_sys::mkdir_p("build/it_shared");
    let lib_ext = if clutch_sys::host_os() == 1 { ".dll" } else if clutch_sys::host_os() == 3 { ".dylib" } else { ".so" };
    let exe_ext = if clutch_sys::host_os() == 1 { ".exe" } else { "" };

    var dll_p: u8[>..] = [];
    dll_p.append("build/it_shared/shared_lib");
    dll_p.append(lib_ext);
    var host_p: u8[>..] = [];
    host_p.append("build/it_shared/host");
    host_p.append(exe_ext);

    var a_dll: u8[>..] = [];
    push_arg(a_dll, bin_p[..]);
    push_arg(a_dll, "build");
    push_arg(a_dll, "--cc");
    push_arg(a_dll, default_test_cc());
    push_arg(a_dll, "--report");
    push_arg(a_dll, "build/it_parity/dll_last.json");
    push_arg(a_dll, "-O0");
    push_arg(a_dll, "--shared");
    push_arg(a_dll, "--header");
    push_arg(a_dll, "build/it_shared/shared_lib.h");
    push_arg(a_dll, "-o");
    push_arg(a_dll, dll_p[..]);
    push_arg(a_dll, "tests/integration/fixtures/shared_lib.goose");
    var out: u8[>..] = [];
    run_cmd_expect_ok(a_dll[..], out);
    assert(file_exists(dll_p[..]));
    assert(file_exists("build/it_shared/shared_lib.h"));

    // Link host.c against the built shared library.
    var a_host: u8[>..] = [];
    push_arg(a_host, default_test_cc());
    push_arg(a_host, "tests/integration/fixtures/host.c");
    push_arg(a_host, dll_p[..]);
    push_arg(a_host, "-o");
    push_arg(a_host, host_p[..]);
    run_cmd_expect_ok(a_host[..], out);

    var r_host: u8[>..] = [];
    push_arg(r_host, host_p[..]);
    var host_out: u8[>..] = [];
    run_cmd_expect_ok(r_host[..], host_out);
    assert(clutch::index_of(host_out[..], "host: add=42 mul=42") >= 0);
}

fn main() {
    test_multi_features_parity_and_warm_cache();
    test_cross_test_goose_cc_passthrough();
    test_shared_library_and_c_host();
    write_stdout("parity_test: ok\n");
}
