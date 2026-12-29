// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Integration test for `clutch build --frontend goosew` with `.build` C11 shim and cache reuse.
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
        write_stdout("command failed:\n");
        write_stdout(out[..]);
        write_stdout("\n");
    }
    assert(rc == 0);
}

fn main() {
    var goose_home: u8[>..] = [];
    clutch_cli::default_goose_home(goose_home);
    var shims_dir: u8[>..] = [];
    shims_dir.append(goose_home[..]);
    shims_dir.append("/clutch/shims");
    var self_p: u8[>..] = [];
    let _ = clutch_sys::self_exe(self_p);
    var gw_path: u8[>..] = [];
    if !clutch_cli::resolve_goosew_binary("", goose_home[..], shims_dir[..], self_p[..], gw_path) {
        write_stdout("goosew_backend_test: skipped (goosew not found)\n");
        return;
    }

    var bin_p: u8[>..] = [];
    clutch_bin_path(bin_p);

    let root = "build/it_goosew";
    if is_dir(root) { let _ = clutch_sys::remove_tree(root); }
    assert(clutch_sys::mkdir_p("build/it_goosew/shim"));

    assert(write_file(
        "build/it_goosew/shim/add_shim.c",
        "#include <stdint.h>\nint64_t gw_test_add(int64_t a, int64_t b) { return a + b + GW_BIAS; }\n",
    ));
    assert(write_file(
        "build/it_goosew/app.build",
        "c_sources = [\"shim/add_shim.c\"];\nc_defines = [\"GW_BIAS=7\"];\n",
    ));
    assert(write_file(
        "build/it_goosew/helper.goose",
        "namespace helper;\nfn twice(x: i64) -> i64 { return x * 2; }\n",
    ));
    assert(write_file(
        "build/it_goosew/app.goose",
        "import std;\nimport helper;\nextern fn gw_add(a: i64, b: i64) -> i64 = \"gw_test_add\";\nfn main() {\n    let v = gw_add(helper::twice(10), 25);\n    assert(v == 52);\n    print(\"GOOSEW_CLUTCH_OK\");\n}\n",
    ));

    let ext = if clutch_sys::host_os() == 1 { ".exe" } else { "" };
    var out_exe: u8[>..] = [];
    out_exe.append("build/it_goosew/app");
    out_exe.append(ext);

    var saved_cache: u8[>..] = [];
    let had_cache = env("CLUTCH_CACHE_DIR", saved_cache);
    let _ = clutch_sys::setenv("CLUTCH_CACHE_DIR", "build/it_goosew/cache");

    var b1: u8[>..] = [];
    push_arg(b1, bin_p[..]);
    push_arg(b1, "build");
    push_arg(b1, "--frontend");
    push_arg(b1, "goosew");
    push_arg(b1, "--c-units");
    push_arg(b1, "2");
    push_arg(b1, "--cc");
    push_arg(b1, "gcc");
    push_arg(b1, "-O0");
    push_arg(b1, "--report");
    push_arg(b1, "build/it_goosew/rep1.json");
    push_arg(b1, "-o");
    push_arg(b1, out_exe[..]);
    push_arg(b1, "build/it_goosew/app.goose");
    var out: u8[>..] = [];
    run_ok(b1[..], out);
    assert(file_exists(out_exe[..]));

    var run_argv: u8[>..] = [];
    push_arg(run_argv, out_exe[..]);
    run_ok(run_argv[..], out);
    assert(clutch::index_of(out[..], "GOOSEW_CLUTCH_OK") >= 0);

    // Second build must hit cache for every unit + C shim.
    var b2: u8[>..] = [];
    push_arg(b2, bin_p[..]);
    push_arg(b2, "build");
    push_arg(b2, "--frontend");
    push_arg(b2, "goosew");
    push_arg(b2, "--c-units");
    push_arg(b2, "2");
    push_arg(b2, "--cc");
    push_arg(b2, "gcc");
    push_arg(b2, "-O0");
    push_arg(b2, "--report");
    push_arg(b2, "build/it_goosew/rep2.json");
    push_arg(b2, "-o");
    push_arg(b2, out_exe[..]);
    push_arg(b2, "build/it_goosew/app.goose");
    run_ok(b2[..], out);

    var rep2: u8[>..] = [];
    assert(read_file("build/it_goosew/rep2.json", rep2));
    assert(clutch::index_of(rep2[..], "\"hits\": 0") < 0);
    assert(clutch::index_of(rep2[..], "\"misses\": 0") >= 0);

    let _ = clutch_sys::setenv("CLUTCH_CACHE_DIR", if had_cache { saved_cache[..] } else { "" });
    write_stdout("goosew_backend_test: ok\n");
}
