// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// End-to-end integration tests for `clutch bloat` (table, JSON, Markdown, --last, --from-c).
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
        write_stdout("bloat cmd failed:\n");
        write_stdout(out[..]);
        write_stdout("\n");
    }
    assert(rc == 0);
}

fn main() {
    var bin_p: u8[>..] = [];
    clutch_bin_path(bin_p);
    let _ = clutch_sys::mkdir_p("build/it_bloat");

    // 1. Fresh `clutch bloat <file.goose>` with table output + isolated report file
    var a1: u8[>..] = [];
    push_arg(a1, bin_p[..]);
    push_arg(a1, "bloat");
    push_arg(a1, "--cc");
    push_arg(a1, "gcc");
    push_arg(a1, "--report");
    push_arg(a1, "build/it_bloat/report.json");
    push_arg(a1, "--sort");
    push_arg(a1, "text");
    push_arg(a1, "tests/integration/fixtures/multi_features.goose");
    var out1: u8[>..] = [];
    run_ok(a1[..], out1);
    assert(clutch::index_of(out1[..], "namespace") >= 0);
    assert(clutch::index_of(out1[..], "dep_a") >= 0);
    assert(clutch::index_of(out1[..], "dep_b") >= 0);
    assert(clutch::index_of(out1[..], "Top specialization families:") >= 0);
    assert(clutch::index_of(out1[..], "dep_a_generic_add_g5") >= 0);

    // 2. `clutch bloat --last --json`
    var a2: u8[>..] = [];
    push_arg(a2, bin_p[..]);
    push_arg(a2, "bloat");
    push_arg(a2, "--last");
    push_arg(a2, "--report");
    push_arg(a2, "build/it_bloat/report.json");
    push_arg(a2, "--json");
    var out2: u8[>..] = [];
    run_ok(a2[..], out2);
    assert(clutch::index_of(out2[..], "\"shards\"") >= 0);
    assert(clutch::index_of(out2[..], "\"dep_a\"") >= 0);
    assert(clutch::index_of(out2[..], "\"peak_rss_kb\"") >= 0);

    // 3. `clutch bloat --last --md --sort cbytes`
    var a3: u8[>..] = [];
    push_arg(a3, bin_p[..]);
    push_arg(a3, "bloat");
    push_arg(a3, "--last");
    push_arg(a3, "--report");
    push_arg(a3, "build/it_bloat/report.json");
    push_arg(a3, "--md");
    push_arg(a3, "--sort");
    push_arg(a3, "cbytes");
    var out3: u8[>..] = [];
    run_ok(a3[..], out3);
    assert(clutch::index_of(out3[..], "| namespace |") >= 0);
    assert(clutch::index_of(out3[..], "| dep_a |") >= 0);
    assert(clutch::index_of(out3[..], "| family | namespace | specs | c_kb |") >= 0);

    // 4. `clutch bloat --from-c` using `goose --standalone -o`
    var a_emit: u8[>..] = [];
    push_arg(a_emit, "goose");
    push_arg(a_emit, "--standalone");
    push_arg(a_emit, "-o");
    push_arg(a_emit, "build/it_bloat/multi.c");
    push_arg(a_emit, "tests/integration/fixtures/multi_features.goose");
    var out_e: u8[>..] = [];
    run_ok(a_emit[..], out_e);
    assert(file_exists("build/it_bloat/multi.c"));

    var a4: u8[>..] = [];
    push_arg(a4, bin_p[..]);
    push_arg(a4, "bloat");
    push_arg(a4, "--from-c");
    push_arg(a4, "build/it_bloat/multi.c");
    push_arg(a4, "--json");
    var out4: u8[>..] = [];
    run_ok(a4[..], out4);
    assert(clutch::index_of(out4[..], "\"dep_a\"") >= 0);
    assert(clutch::index_of(out4[..], "dep_a_generic_add_g5") >= 0);
    assert(clutch::index_of(out4[..], "\"specs\":2") >= 0);

    write_stdout("bloat_test: ok\n");
}
