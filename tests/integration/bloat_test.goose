// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// End-to-end integration tests for `clutch bloat` (table, JSON, Markdown, --last, --from-c).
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
    push_arg(a4, "--report");
    push_arg(a4, "build/it_bloat/from_c_report.json");
    push_arg(a4, "--json");
    var out4: u8[>..] = [];
    run_ok(a4[..], out4);
    assert(clutch::index_of(out4[..], "\"dep_a\"") >= 0);
    assert(clutch::index_of(out4[..], "dep_a_generic_add_g5") >= 0);
    assert(clutch::index_of(out4[..], "\"specs\":2") >= 0);

    // 5. `clutch bloat --help` exits 0 and documents --diff
    var a5: u8[>..] = [];
    push_arg(a5, bin_p[..]);
    push_arg(a5, "bloat");
    push_arg(a5, "--help");
    var out5: u8[>..] = [];
    run_ok(a5[..], out5);
    assert(clutch::index_of(out5[..], "--diff") >= 0);
    assert(clutch::index_of(out5[..], "--last") >= 0);
    assert(clutch::index_of(out5[..], "--from-c") >= 0);

    // 6. `clutch bloat --diff <before.json> <after.json>` in table, md, and json formats
    let before_json =
        "{\n  \"total_c_bytes\": 20480,\n  \"hits\": 1,\n  \"misses\": 1,\n  \"split_ms\": 10,\n  \"compile_wall_ms\": 500,\n  \"link_ms\": 40,\n  \"peak_rss_kb\": 10000,\n  \"shards\": [\n    {\"shard\":\"a0\",\"ns\":\"dep_a\",\"c_bytes\":10240,\"fn_count\":4,\"compile_ms\":300,\"peak_rss_kb\":6000,\"text_bytes\":4096,\"rodata_bytes\":1024,\"cache_hit\":false},\n    {\"shard\":\"b0\",\"ns\":\"dep_b\",\"c_bytes\":10240,\"fn_count\":2,\"compile_ms\":200,\"peak_rss_kb\":5000,\"text_bytes\":2048,\"rodata_bytes\":512,\"cache_hit\":true}\n  ],\n  \"spec_families\": [\n    {\"name\":\"vec_push_g1\",\"ns\":\"dep_a\",\"specs\":2,\"c_bytes\":2048}\n  ]\n}\n";
    let after_json =
        "{\n  \"total_c_bytes\": 33280,\n  \"hits\": 1,\n  \"misses\": 2,\n  \"split_ms\": 15,\n  \"compile_wall_ms\": 400,\n  \"link_ms\": 40,\n  \"peak_rss_kb\": 12000,\n  \"shards\": [\n    {\"shard\":\"a0\",\"ns\":\"dep_a\",\"c_bytes\":14336,\"fn_count\":6,\"compile_ms\":150,\"peak_rss_kb\":5500,\"text_bytes\":6144,\"rodata_bytes\":512,\"cache_hit\":false},\n    {\"shard\":\"b0\",\"ns\":\"dep_b\",\"c_bytes\":10240,\"fn_count\":2,\"compile_ms\":200,\"peak_rss_kb\":5000,\"text_bytes\":2048,\"rodata_bytes\":512,\"cache_hit\":true},\n    {\"shard\":\"c0\",\"ns\":\"dep_new\",\"c_bytes\":8704,\"fn_count\":3,\"compile_ms\":120,\"peak_rss_kb\":4000,\"text_bytes\":3072,\"rodata_bytes\":256,\"cache_hit\":false}\n  ],\n  \"spec_families\": [\n    {\"name\":\"vec_push_g1\",\"ns\":\"dep_a\",\"specs\":4,\"c_bytes\":5120}\n  ]\n}\n";
    assert(write_file("build/it_bloat/before.json", before_json));
    assert(write_file("build/it_bloat/after.json", after_json));

    var a6: u8[>..] = [];
    push_arg(a6, bin_p[..]);
    push_arg(a6, "bloat");
    push_arg(a6, "--diff");
    push_arg(a6, "build/it_bloat/before.json");
    push_arg(a6, "build/it_bloat/after.json");
    push_arg(a6, "--sort");
    push_arg(a6, "text");
    var out6: u8[>..] = [];
    run_ok(a6[..], out6);
    assert(clutch::index_of(out6[..], "clutch bloat diff:") >= 0);
    assert(clutch::index_of(out6[..], "dep_new") >= 0);
    assert(clutch::index_of(out6[..], "dep_a") >= 0);
    assert(clutch::index_of(out6[..], "-150 ms") >= 0);
    assert(clutch::index_of(out6[..], "+4.0 KB") >= 0);
    assert(clutch::index_of(out6[..], "vec_push_g1") >= 0);
    assert(clutch::index_of(out6[..], "+3.0 KB") >= 0);
    assert(clutch::index_of(out6[..], "dep_new") < clutch::index_of(out6[..], "dep_a"));

    var a7: u8[>..] = [];
    push_arg(a7, bin_p[..]);
    push_arg(a7, "bloat");
    push_arg(a7, "--diff");
    push_arg(a7, "build/it_bloat/before.json");
    push_arg(a7, "build/it_bloat/after.json");
    push_arg(a7, "--md");
    var out7: u8[>..] = [];
    run_ok(a7[..], out7);
    assert(clutch::index_of(out7[..], "| namespace | shards | fns |") >= 0);
    assert(clutch::index_of(out7[..], "| dep_new |") >= 0);
    assert(clutch::index_of(out7[..], "| vec_push_g1 | dep_a | +2 | +3.0 KB |") >= 0);

    var a8: u8[>..] = [];
    push_arg(a8, bin_p[..]);
    push_arg(a8, "bloat");
    push_arg(a8, "--diff");
    push_arg(a8, "build/it_bloat/before.json");
    push_arg(a8, "build/it_bloat/after.json");
    push_arg(a8, "--json");
    var out8: u8[>..] = [];
    run_ok(a8[..], out8);
    assert(clutch::index_of(out8[..], "\"total_c_bytes\":12800") >= 0);
    assert(clutch::index_of(out8[..], "\"ns\":\"dep_new\"") >= 0);
    assert(clutch::index_of(out8[..], "\"compile_ms\":-150") >= 0);
    assert(clutch::index_of(out8[..], "\"name\":\"vec_push_g1\",\"ns\":\"dep_a\",\"specs\":2,\"c_bytes\":3072") >= 0);

    // 7. Missing file returns non-zero
    var a9: u8[>..] = [];
    push_arg(a9, bin_p[..]);
    push_arg(a9, "bloat");
    push_arg(a9, "--diff");
    push_arg(a9, "build/it_bloat/does_not_exist.json");
    push_arg(a9, "build/it_bloat/after.json");
    var out9: u8[>..] = [];
    let rc9 = clutch_sys::exec_argv_capture(a9[..], out9);
    assert(rc9 != 0);

    write_stdout("bloat_test: ok\n");
}
