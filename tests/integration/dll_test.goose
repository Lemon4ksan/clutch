// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// End-to-end integration test for Level 2 `clutch dll` build, status, cross-branch restore, and clean.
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
        write_stdout("dll cmd failed:\n");
        write_stdout(out[..]);
        write_stdout("\n");
    }
    assert(rc == 0);
}

fn main() {
    var bin_p: u8[>..] = [];
    clutch_bin_path(bin_p);

    let ws = "build/it_dll";
    let _ = clutch_sys::mkdir_p("build/it_dll/src");
    let _ = clutch_sys::mkdir_p("build/it_dll/out");

    let src_v1: const u8[:] = "import std;\nexport fn dll_calc(x: i64) -> i64 { return x * 3 + 7; }\n";
    let src_v2: const u8[:] = "import std;\nexport fn dll_calc(x: i64) -> i64 { return x * 5 + 1; }\n";
    assert(write_file("build/it_dll/src/calc.goose", src_v1));

    let toml: const u8[:] =
        "[toolchain]\ncc = \"gcc\"\n\n[[dll]]\nname = \"calc\"\nentry = \"build/it_dll/src/calc.goose\"\nwatch_dirs = [\"build/it_dll/src\"]\nout_dir = \"build/it_dll/out\"\nout_header = \"build/it_dll/out/calc.h\"\n";
    assert(write_file("build/it_dll/clutch.toml", toml));

    // Clean any prior artifacts
    var a_clean: u8[>..] = [];
    push_arg(a_clean, bin_p[..]);
    push_arg(a_clean, "dll");
    push_arg(a_clean, "clean");
    push_arg(a_clean, "--config");
    push_arg(a_clean, "build/it_dll/clutch.toml");
    var out: u8[>..] = [];
    run_ok(a_clean[..], out);

    // 1. Build v1
    var a_b: u8[>..] = [];
    push_arg(a_b, bin_p[..]);
    push_arg(a_b, "dll");
    push_arg(a_b, "build");
    push_arg(a_b, "--config");
    push_arg(a_b, "build/it_dll/clutch.toml");
    run_ok(a_b[..], out);
    assert(clutch::index_of(out[..], "calc") >= 0);
    assert(file_exists("build/it_dll/out/calc.h"));

    // 2. Status must be fresh
    var a_st: u8[>..] = [];
    push_arg(a_st, bin_p[..]);
    push_arg(a_st, "dll");
    push_arg(a_st, "status");
    push_arg(a_st, "--config");
    push_arg(a_st, "build/it_dll/clutch.toml");
    run_ok(a_st[..], out);
    assert(clutch::index_of(out[..], "fresh") >= 0);

    // 3. Second build with no edits -> up-to-date (no rebuild)
    run_ok(a_b[..], out);
    assert(clutch::index_of(out[..], "up-to-date") >= 0);

    // 4. Branch switch A -> B (edit source to v2 -> must rebuild)
    assert(write_file("build/it_dll/src/calc.goose", src_v2));
    run_ok(a_st[..], out);
    assert(clutch::index_of(out[..], "stale") >= 0);
    run_ok(a_b[..], out);
    assert(clutch::index_of(out[..], "building calc") >= 0 || clutch::index_of(out[..], "restored") >= 0);

    // 5. Branch switch B -> A (restore source to v1 -> MUST restore from DLL cache without recompiling!)
    assert(write_file("build/it_dll/src/calc.goose", src_v1));
    run_ok(a_st[..], out);
    assert(clutch::index_of(out[..], "cached") >= 0);
    run_ok(a_b[..], out);
    assert(clutch::index_of(out[..], "restored") >= 0);

    // 6. Clean removes stamp and DLL artifacts
    run_ok(a_clean[..], out);
    var stamp_p: u8[>..] = [];
    if clutch_sys::host_os() == 1 {
        stamp_p.append("build/it_dll/out/calc.dll.clutch-stamp");
    } else if clutch_sys::host_os() == 3 {
        stamp_p.append("build/it_dll/out/libcalc.dylib.clutch-stamp");
    } else {
        stamp_p.append("build/it_dll/out/libcalc.so.clutch-stamp");
    }
    assert(!file_exists(stamp_p[..]));
    let _ = ws;

    write_stdout("dll_test: ok\n");
}
