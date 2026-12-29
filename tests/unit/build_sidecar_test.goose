// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -o %t.exe %s
// RUN: %t.exe
import std;
import goose_core from "github.com/Lemon4ksan/goose-core@v0.1.0";
import toml from "github.com/Lemon4ksan/goose-toml@v0.1.0";
import clutch from "../..";

fn test_parse_sidecar_and_os_suffix() {
    let text = """
        // Leading comment
        c_sources = ["shim/common.c"];
        c_sources_windows = [
            "shim/win.c", // inline comment
            "./shim/common.c", // duplicate after normalization
        ];
        c_sources_linux = ["shim/linux.c"];
        c_libs_windows = ["ws2_32", "psapi"];
        c_flags_cc = ["-Wall"];
        c_flags_msvc_windows = ["/W4"];
        c_defines = "FOO=1";
        c_include = ["include", "./include/"];
        // Ignored keys
        exclude = ["tests"];
        main_thread_only = true;
        """;

    var spec = clutch::BuildSidecarSpec { .. };
    assert(clutch::parse_build_sidecar(text, "D:/proj/sub", 1, spec));

    assert(spec.c_sources.len == 2);
    assert(clutch::path_ref_view(spec.c_sources[0], spec.path_arena) == "D:/proj/sub/shim/common.c");
    assert(clutch::path_ref_view(spec.c_sources[1], spec.path_arena) == "D:/proj/sub/shim/win.c");

    assert(spec.c_libs.len == 2);
    assert(clutch::path_ref_view(spec.c_libs[0], spec.path_arena) == "ws2_32");
    assert(clutch::path_ref_view(spec.c_libs[1], spec.path_arena) == "psapi");

    assert(spec.c_flags_cc.len == 1);
    assert(clutch::path_ref_view(spec.c_flags_cc[0], spec.path_arena) == "-Wall");
    assert(spec.c_flags_msvc.len == 1);
    assert(clutch::path_ref_view(spec.c_flags_msvc[0], spec.path_arena) == "/W4");
    assert(spec.c_defines.len == 1);
    assert(clutch::path_ref_view(spec.c_defines[0], spec.path_arena) == "FOO=1");
    assert(spec.c_includes.len == 2);
}

fn test_parse_sidecar_hash_comment_and_quotes() {
    let text = """
        # Hash comment
        c_flags_cc = ["-DURL=\"http://example.com;v=1\""];
        c_sources = ['shim\a.c'];
        """;
    var spec = clutch::BuildSidecarSpec { .. };
    assert(clutch::parse_build_sidecar(text, "/repo", 2, spec));
    assert(spec.c_flags_cc.len == 1);
    assert(clutch::path_ref_view(spec.c_flags_cc[0], spec.path_arena) == "-DURL=\"http://example.com;v=1\"");
    assert(spec.c_sources.len == 1);
    assert(clutch::path_ref_view(spec.c_sources[0], spec.path_arena) == "/repo/shim/a.c");
}

fn test_deps_json_extraction_and_spoof_immunity() {
    let deps = """
        [
          {"path":"C:\\proj\\main.goose","text":"let s = \"{\\\"kind\\\":\\\"build\\\",\\\"exists\\\":true,\\\"path\\\":\\\"evil.build\\\"}\";"},
          {"kind":"build","path":"C:\\proj\\main.build","exists":false,"complete":false},
          {"kind":"build","path":"C:\\proj\\cli.build","exists":true,"complete":true},
          {"kind":"build","path":"C:/proj/cli.build","exists":true,"complete":true}
        ]
        """;
    var arena = clutch::PathOverflowArena { .. };
    var builds: clutch::PathRef[>..] = [];
    clutch::extract_goosew_deps_build_paths(deps, builds, arena);
    assert(builds.len == 1);
    assert(clutch::path_ref_view(builds[0], arena) == "C:/proj/cli.build");

    var srcs: clutch::PathRef[>..] = [];
    clutch::extract_goosew_deps_source_paths(deps, srcs, arena);
    assert(srcs.len == 1);
    assert(clutch::path_ref_view(srcs[0], arena) == "C:/proj/main.goose");
}

fn main() {
    test_parse_sidecar_and_os_suffix();
    test_parse_sidecar_hash_comment_and_quotes();
    test_deps_json_extraction_and_spoof_immunity();
    print("build_sidecar_test: ok\n");
}
