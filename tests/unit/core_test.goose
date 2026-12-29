// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -o %t.exe %s
// RUN: %t.exe
import std;
import os;
import goose_core from "github.com/Lemon4ksan/goose-core@v0.1.0";
import toml from "github.com/Lemon4ksan/goose-toml@v0.1.0";
import clutch from "../..";

fn test_bytes_helpers() {
    assert(clutch::slice_eq("abc", "abc"));
    assert(!clutch::slice_eq("abc", "abd"));
    assert(!clutch::slice_eq("ab", "abc"));
    assert(clutch::slice_eq("", ""));

    assert(clutch::starts_with("clutch.toml", "clutch"));
    assert(!clutch::starts_with("cli", "clutch"));
    assert(clutch::ends_with("core/bytes.goose", ".goose"));
    assert(!clutch::ends_with("core/bytes.c", ".goose"));

    assert(clutch::index_of("hello clutch world", "clutch") == 6);
    assert(clutch::index_of("hello", "") == 0);
    assert(clutch::index_of("hello", "xyz") == -1);
    assert(clutch::index_of_byte("a/b/c", '/') == 1);
    assert(clutch::index_of_byte("abc", '/') == -1);
    assert(clutch::last_index_of_byte("a/b/c", '/') == 3);
    assert(clutch::last_index_of_byte("abc", '/') == -1);

    assert(clutch::trim_ascii("  \t\r\nhello world \n\t ") == "hello world");
    assert(clutch::trim_ascii("   \t\r\n ") == "");

    let l1, r1 = clutch::take_next_line("first\r\nsecond\nthird");
    assert(l1 == "first");
    let l2, r2 = clutch::take_next_line(r1);
    assert(l2 == "second");
    let l3, r3 = clutch::take_next_line(r2);
    assert(l3 == "third");
    assert(r3.len == 0);

    let l_empty, r_empty = clutch::take_next_line("");
    assert(l_empty.len == 0 && r_empty.len == 0);

    assert(clutch::index_of("abc", "abcd") == -1);
    assert(clutch::index_of("abc", "bc") == 1);

    assert(clutch::glob_match("anser*", "anser_browser") == true);
    assert(clutch::glob_match("wing", "kiln") == false);
    assert(clutch::glob_match("*", "anything") == true);
    assert(clutch::glob_match("**", "anything") == true);
    assert(clutch::glob_match("", "") == true);
    assert(clutch::glob_match("", "a") == false);
    assert(clutch::glob_match("a?c", "abc") == true);
    assert(clutch::glob_match("a?c", "ac") == false);
    assert(clutch::glob_match("*_test.goose", "core_test.goose") == true);

    let v1, ok1 = clutch::parse_i64("-42");
    assert(ok1 && v1 == -42);

    let v2, ok2 = clutch::parse_i64("  +1024 \t");
    assert(ok2 && v2 == 1024);

    let v_max, ok_max = clutch::parse_i64("9223372036854775807");
    assert(ok_max && v_max == 9223372036854775807);

    let v_min, ok_min = clutch::parse_i64("-9223372036854775808");
    assert(ok_min && v_min == (-9223372036854775807 - 1));

    let _, bad_empty = clutch::parse_i64("");
    assert(!bad_empty);
    let _, bad_alpha = clutch::parse_i64("12x");
    assert(!bad_alpha);
    let _, bad_ovf = clutch::parse_i64("9223372036854775808");
    assert(!bad_ovf);
    let _, bad_space_neg = clutch::parse_i64("- 42");
    assert(!bad_space_neg);
    let _, bad_space_pos = clutch::parse_i64("+ 8");
    assert(!bad_space_pos);
    let _, bad_tab_neg = clutch::parse_i64("-\t1");
    assert(!bad_tab_neg);

    var buf: u8[>..] = [];
    clutch::append_u64(buf, 0);
    assert(buf == "0");
    buf.clear();
    clutch::append_u64(buf, 123456);
    assert(buf == "123456");

    buf.clear();
    clutch::append_i64(buf, -42);
    assert(buf == "-42");
    buf.clear();
    clutch::append_i64(buf, (-9223372036854775807 - 1));
    assert(buf == "-9223372036854775808");

    buf.clear();
    clutch::append_hex64(buf, 0);
    assert(buf == "0000000000000000");
    buf.clear();
    clutch::append_hex64(buf, 1);
    assert(buf == "0000000000000001");
    buf.clear();
    clutch::append_hex64(buf, 0xdeadbeefcafebabe);
    assert(buf == "deadbeefcafebabe");

    buf.clear();
    clutch::append_json_escaped(buf, "a\"b\\c\n\r\t");
    assert(buf == "a\\\"b\\\\c\\n\\r\\t");
    var ctrl: u8[3] = [1, 8, 12];
    buf.clear();
    clutch::append_json_escaped(buf, ctrl[..]);
    assert(buf == "\\u0001\\b\\f");

    buf.clear();
    clutch::normalize_slashes("C:\\projects\\clutch\\core\\bytes.goose", buf);
    assert(buf == "C:/projects/clutch/core/bytes.goose");

    var fixed_out: u8[..64] = [];
    clutch::append_u64(fixed_out, 77);
    clutch::normalize_slashes("\\x", fixed_out);
    assert(fixed_out == "77/x");

    assert(clutch::ascii_lower('Z') == 'z');
    assert(clutch::ascii_lower('a') == 'a');
    let d1, dr1 = clutch::take_next_delim("a,b", ',');
    assert(d1 == "a" && dr1 == "b");
    let u_ok_val, u_ok = clutch::parse_u64("42");
    assert(u_ok && u_ok_val == 42);
    var small_dst: u8[..3] = [];
    assert(clutch::set_bounded(small_dst, "ok"));
    assert(!clutch::set_bounded(small_dst, "toolong"));
}

fn test_sha256_nist_vectors() {
    var h: u8[>..] = [];
    clutch::sha256_hex("", h);
    assert(h == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");

    h.clear();
    clutch::sha256_hex("abc", h);
    assert(h == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");

    h.clear();
    clutch::sha256_hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", h);
    assert(h == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1");

    var h16: u8[..32] = [];
    clutch::sha256_hex16("abc", h16);
    assert(h16 == "ba7816bf8f01cfea");

    var a55: u8[55] = ['a'; 55];
    h.clear();
    clutch::sha256_hex(a55[..], h);
    assert(h == "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318");

    var a56: u8[56] = ['a'; 56];
    h.clear();
    clutch::sha256_hex(a56[..], h);
    assert(h == "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a");

    var a64: u8[64] = ['a'; 64];
    h.clear();
    clutch::sha256_hex(a64[..], h);
    assert(h == "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb");

    var a128: u8[128] = ['a'; 128];
    h.clear();
    clutch::sha256_hex(a128[..], h);
    assert(h == "6836cf13bac400e9105071cd6af47084dfacad4e5e302c94bfed24e013afb73e");

    let raw = clutch::sha256("abc");
    assert(raw[0] == 0xba && raw[1] == 0x78 && raw[31] == 0xad);

    assert(clutch::fnv1a_64("") == 14695981039346656037);
    assert(clutch::fnv1a_64("a") == 12638187200555641996);
    assert(clutch::fnv1a_64("foobar") == 9625390261332436968);
}

fn test_config_defaults_and_empty() {
    var cfg = clutch::ClutchConfig { .. };
    assert(cfg.max_shard_mb == 4);
    assert(cfg.coalesce_kb == 64);
    assert(cfg.jobs == 0);
    assert(cfg.lto == "none");
    assert(clutch::cfg_cc(cfg) == "auto");
    assert(!cfg.keep_shards);

    assert(clutch::parse_config_toml("# empty config\n", cfg));
    assert(cfg.max_shard_mb == 4);
    assert(cfg.coalesce_kb == 64);
    assert(cfg.jobs == 0);
    assert(cfg.lto == "none");
    assert(clutch::cfg_cc(cfg) == "auto");
}

fn test_config_parse_and_profile_match() {
    let toml = """
        # clutch config
        [build]
        max_shard_mb = 8 # shard cap
        coalesce_kb = 128
        jobs = "auto"
        default_profile = "dev"
        lto = "thin"
        launcher = "sccache"
        keep_shards = true

        [toolchain]
        cc = "mingw-clang"
        cc_flags = ["-fno-store-merging", "-mno-avx"]
        passthrough_flags = ["-Wno-unused-parameter"]
        ld_flags = ["-Wl,--stack,33554432"]

        [profile.dev]
        "anser" = { opt = "O0", debug = true }
        "anser_*" = { opt = "O1", debug = true }
        "*" = { opt = "O2", debug = false }

        [profile.asan]
        "*" = { opt = "O2" }
        "wing" = { opt = "O1", debug = true, sanitize = ["address", "undefined"] }

        [[dll]]
        name = "kiln"
        entry = "../kiln/ffi/kiln_dll.goose"
        out_dir = "build/dll"
        out_header = "build/dll/kiln.h"
        watch_dirs = ["../kiln", "../shared"]
        goose_flags = ["-O2", "-g"]

        [[dll]]
        name = "icu"
        entry = "../goose-icu/icu.goose"
        out_dir = "build/dll"
        out_dll = "build/dll/custom_icu.dll"
        watch_dirs = ["../goose-icu"]
        goose_flags = []
        """;

    var cfg = clutch::ClutchConfig { .. };
    assert(clutch::parse_config_toml(toml, cfg));

    assert(cfg.max_shard_mb == 8);
    assert(cfg.coalesce_kb == 128);
    assert(cfg.jobs == 0);
    assert(cfg.default_profile == "dev");
    assert(cfg.lto == "thin");
    assert(cfg.launcher == "sccache");
    assert(cfg.keep_shards == true);

    assert(clutch::cfg_cc(cfg) == "mingw-clang");
    assert(cfg.cc_flags == "-fno-store-merging\n-mno-avx");
    assert(cfg.passthrough_flags == "-Wno-unused-parameter");
    assert(cfg.ld_flags == "-Wl,--stack,33554432");

    assert(cfg.dlls.len == 2);
    let d0 .= cfg.dlls[0];
    assert(d0.name == "kiln");
    assert(clutch::dll_entry(cfg, d0) == "../kiln/ffi/kiln_dll.goose");
    assert(clutch::dll_out_dir(cfg, d0) == "build/dll");
    assert(clutch::dll_out_dll(cfg, d0) == "");
    assert(clutch::dll_out_header(cfg, d0) == "build/dll/kiln.h");
    assert(clutch::dll_watch_dirs(cfg, d0) == "../kiln\n../shared");
    assert(d0.goose_flags == "-O2\n-g");

    let d1 .= cfg.dlls[1];
    assert(d1.name == "icu");
    assert(clutch::dll_entry(cfg, d1) == "../goose-icu/icu.goose");
    assert(clutch::dll_out_dir(cfg, d1) == "build/dll");
    assert(clutch::dll_out_dll(cfg, d1) == "build/dll/custom_icu.dll");
    assert(clutch::dll_out_header(cfg, d1) == "");
    assert(clutch::dll_watch_dirs(cfg, d1) == "../goose-icu");
    assert(d1.goose_flags == "");

    var rule = clutch::ProfileRule { .. };
    assert(clutch::resolve_ns_rule(cfg, "dev", "anser", rule));
    assert(rule.opt == "O0");
    assert(rule.has_debug && rule.debug);
    assert(rule.sanitizers == "");

    assert(clutch::resolve_ns_rule(cfg, "dev", "anser_browser", rule));
    assert(rule.opt == "O1");
    assert(rule.has_debug && rule.debug);

    assert(clutch::resolve_ns_rule(cfg, "dev", "kiln", rule));
    assert(rule.opt == "O2");
    assert(rule.has_debug && !rule.debug);

    assert(clutch::resolve_ns_rule(cfg, "asan", "wing", rule));
    assert(rule.opt == "O1");
    assert(rule.has_debug && rule.debug);
    assert(rule.sanitizers == "address,undefined");

    assert(clutch::resolve_ns_rule(cfg, "asan", "kiln", rule));
    assert(rule.opt == "O2");
    assert(!rule.has_debug && !rule.debug);
    assert(rule.sanitizers == "");

    assert(!clutch::resolve_ns_rule(cfg, "nonexistent", "kiln", rule));
}

fn test_config_multiline_and_literal_strings() {
    let toml = """
        [toolchain]
        cc = 'C:\Program Files\LLVM\bin\clang.exe'
        cc_flags = [ # open array
            "-DFOO=\"bar\"", # escaped quotes
            "-Wall",
        ] # trailing comment

        [[dll]]
        name = "wing"
        entry = "wing.goose"
        out_dir = "build/dll"
        watch_dirs = [
            "../wing",
            "../crypto",
        ]
        """;

    var cfg = clutch::ClutchConfig { .. };
    assert(clutch::parse_config_toml(toml, cfg));
    assert(clutch::cfg_cc(cfg) == "C:\\Program Files\\LLVM\\bin\\clang.exe");
    assert(cfg.cc_flags == "-DFOO=\"bar\"\n-Wall");
    assert(cfg.dlls.len == 1);
    assert(clutch::dll_watch_dirs(cfg, cfg.dlls[0]) == "../wing\n../crypto");
}

fn test_config_load_upward_and_env() {
    make_dir("build");
    make_dir("build/tmp_cfg_test");
    make_dir("build/tmp_cfg_test/a");
    make_dir("build/tmp_cfg_test/a/b");
    make_dir("build/tmp_cfg_test/a/b/c");
    assert(write_file("build/tmp_cfg_test/clutch.toml", "[build]\nmax_shard_mb = 16\njobs = 6\n"));

    var cfg = clutch::ClutchConfig { .. };
    assert(clutch::load_config("build/tmp_cfg_test/a/b/c", cfg));
    assert(cfg.max_shard_mb == 16);
    assert(cfg.jobs == 6);

    var missing_cfg = clutch::ClutchConfig { .. };
    assert(!clutch::load_config("build/does_not_exist_12345/sub", missing_cfg));
    assert(!clutch::load_config("Z:/does_not_exist_clutch_12345/a/b", missing_cfg));
    assert(missing_cfg.max_shard_mb == 4);
    assert(clutch::cfg_cc(missing_cfg) == "auto");

    clutch::apply_env_overrides(cfg);
    assert(clutch::apply_env_kv("CLUTCH_PROFILE", "asan", cfg));
    assert(cfg.default_profile == "asan");
    assert(clutch::apply_env_kv("CLUTCH_OPT", "O0", cfg));
    assert(cfg.opt_override == "O0");
    assert(clutch::apply_env_kv("CLUTCH_JOBS", "12", cfg));
    assert(cfg.jobs == 12);
    assert(clutch::apply_env_kv("CLUTCH_JOBS", "auto", cfg));
    assert(cfg.jobs == 0);
    assert(!clutch::apply_env_kv("CLUTCH_JOBS", "-3", cfg));
    assert(!clutch::apply_env_kv("CLUTCH_JOBS", "bad", cfg));
    assert(!clutch::apply_env_kv("CLUTCH_OPT", "", cfg));
    assert(clutch::apply_env_kv("CLUTCH_LTO", "thin", cfg));
    assert(cfg.lto == "thin");
    assert(clutch::apply_env_kv("CLUTCH_CACHE_DIR", "D:/tmp/clutch-cache", cfg));
    assert(clutch::cfg_cache_dir(cfg) == "D:/tmp/clutch-cache");
    assert(clutch::apply_env_kv("CLUTCH_REAL_CC", "C:/LLVM/bin/clang.exe", cfg));
    assert(clutch::cfg_cc(cfg) == "C:/LLVM/bin/clang.exe");

    var env_cfg = clutch::ClutchConfig { .. };
    assert(clutch::parse_config_toml("[profile.dev]\n\"anser\" = { opt = \"O2\", debug = true }\n", env_cfg));
    assert(clutch::apply_env_kv("CLUTCH_OPT", "O0", env_cfg));
    var r = clutch::ProfileRule { .. };
    assert(clutch::resolve_ns_rule(env_cfg, "dev", "anser", r));
    assert(r.opt == "O0" && r.debug);
    assert(!clutch::resolve_ns_rule(env_cfg, "dev", "other", r));

    delete_file("build/tmp_cfg_test/clutch.toml");
    delete_dir("build/tmp_cfg_test/a/b/c");
    delete_dir("build/tmp_cfg_test/a/b");
    delete_dir("build/tmp_cfg_test/a");
    delete_dir("build/tmp_cfg_test");
}

fn test_config_reuse_and_rollback() {
    let first = """
        [build]
        max_shard_mb = 16
        [toolchain]
        cc_flags = ["-Wall"]
        [profile.dev]
        "*" = { opt = "O0", debug = true }
        [[dll]]
        name = "kiln"
        entry = "kiln.goose"
        out_dir = "build/dll"
        """;

    var cfg = clutch::ClutchConfig { .. };
    assert(clutch::parse_config_toml(first, cfg));
    assert(cfg.max_shard_mb == 16);
    assert(cfg.cc_flags == "-Wall");
    assert(cfg.rules.len == 1);
    assert(cfg.dlls.len == 1);

    // Invalid TOML mid-file must not partially mutate `cfg`.
    assert(!clutch::parse_config_toml("[build]\nmax_shard_mb = 99\n[toolchain]\ncc_flags = [\"-O3\"]\n[broken\n", cfg));
    assert(cfg.max_shard_mb == 16);
    assert(cfg.cc_flags == "-Wall");
    assert(cfg.rules.len == 1);
    assert(cfg.dlls.len == 1);

    // Reusing `cfg` for a second valid parse must reset prior fields, rules, dlls, and flags.
    assert(clutch::parse_config_toml("[build]\ncoalesce_kb = 32\n", cfg));
    assert(cfg.max_shard_mb == 4);
    assert(cfg.coalesce_kb == 32);
    assert(cfg.cc_flags == "");
    assert(cfg.rules.len == 0);
    assert(cfg.dlls.len == 0);
}

fn test_config_invalid_toml() {
    var cfg = clutch::ClutchConfig { .. };
    assert(!clutch::parse_config_toml("[build\nmax_shard_mb = 4\n", cfg));
    assert(!clutch::parse_config_toml("[build] [extra]\nmax_shard_mb = 4\n", cfg));
    assert(!clutch::parse_config_toml("[[dll]] [[extra]]\nname = \"x\"\n", cfg));
    assert(!clutch::parse_config_toml("[build] trailing\n", cfg));
    assert(!clutch::parse_config_toml("[a[b]]\n", cfg));
    assert(!clutch::parse_config_toml("[build]\nmax_shard_mb = notanint\n", cfg));
    assert(!clutch::parse_config_toml("[build]\nmax_shard_mb = 0\n", cfg));
    assert(!clutch::parse_config_toml("[build]\nkeep_shards = maybe\n", cfg));
    assert(!clutch::parse_config_toml("[build]\nno_equals_here\n", cfg));
    assert(!clutch::parse_config_toml("[build]\nlto = \"unclosed\n", cfg));
    assert(!clutch::parse_config_toml("[build]\nlto = \"bad\\q\"\n", cfg));
    assert(!clutch::parse_config_toml("[toolchain]\ncc_flags = [\"a\", , \"b\"]\n", cfg));
    assert(!clutch::parse_config_toml("[toolchain]\ncc_flags = [\n\"a\"\n", cfg));
    assert(!clutch::parse_config_toml("[profile.dev]\n\"*\" = { opt = \"O0\"\n", cfg));
}

fn fill_repeat(dst: u8[>..]&, ch: u8, count: i64) {
    dst.clear();
    for _ in count {
        dst.push(ch);
    }
}

fn test_path_ref_inline_spill_and_guards() {
    var arena = clutch::PathOverflowArena { .. };
    var p = clutch::PathRef { .. };

    assert(clutch::path_ref_len(p) == 0);
    assert(p.src_kind == clutch::PATH_SRC_INLINE);
    assert(clutch::path_ref_view(p, arena) == "");

    // Inline path (<= 256 bytes) leaves arena empty.
    assert(clutch::path_ref_set(p, arena, "src/main.goose"));
    assert(p.src_kind == clutch::PATH_SRC_INLINE);
    assert(clutch::path_ref_len(p) == 14);
    assert(clutch::path_ref_view(p, arena) == "src/main.goose");
    assert(arena.spill_bytes.len == 0);

    // Exact inline boundary: 256 bytes stays inline, 257 bytes spills.
    var buf256: u8[>..] = [];
    fill_repeat(buf256, 'a', 256);
    assert(clutch::path_ref_set(p, arena, buf256[..]));
    assert(p.src_kind == clutch::PATH_SRC_INLINE);
    assert(clutch::path_ref_len(p) == 256);
    assert(clutch::path_ref_view(p, arena) == buf256[..]);
    assert(arena.spill_bytes.len == 0);

    var buf257: u8[>..] = [];
    fill_repeat(buf257, 'b', 257);
    buf257[0] = 'X';
    buf257[256] = 'Y';
    var p257 = clutch::PathRef { .. };
    assert(clutch::path_ref_set(p257, arena, buf257[..]));
    assert(p257.src_kind == clutch::PATH_SRC_OVERFLOW);
    assert(clutch::path_ref_len(p257) == 257);
    assert(clutch::path_ref_view(p257, arena) == buf257[..]);
    assert(arena.spill_bytes.len == 257);

    // 600-byte spill path coexists with earlier spilled 257-byte PathRef.
    var buf600: u8[>..] = [];
    fill_repeat(buf600, 'c', 600);
    buf600[0] = 'M';
    buf600[599] = 'N';
    assert(clutch::path_ref_set(p, arena, buf600[..]));
    assert(p.src_kind == clutch::PATH_SRC_OVERFLOW);
    assert(clutch::path_ref_len(p) == 600);
    assert(clutch::path_ref_view(p, arena) == buf600[..]);
    assert(clutch::path_ref_view(p257, arena) == buf257[..]);
    assert(arena.spill_bytes.len == 857);

    // Self-aliasing set from own view works for both overflow and inline paths.
    assert(clutch::path_ref_set(p, arena, clutch::path_ref_view(p, arena)));
    assert(clutch::path_ref_view(p, arena) == buf600[..]);

    // Reject > MAX_OVERFLOW_PATH_BYTES (65536) without mutating dst or arena.
    var over_max: u8[>..] = [];
    fill_repeat(over_max, 'd', 65537);
    let saved_spill_len = arena.spill_bytes.len;
    assert(!clutch::path_ref_set(p, arena, over_max[..]));
    assert(arena.spill_bytes.len == saved_spill_len);
    assert(clutch::path_ref_len(p) == 600);
    assert(clutch::path_ref_view(p, arena) == buf600[..]);

    // Exact 65536-byte path succeeds in an independent arena.
    var max_arena = clutch::PathOverflowArena { .. };
    var p_max = clutch::PathRef { .. };
    var exact_max: u8[>..] = [];
    fill_repeat(exact_max, 'e', 65536);
    exact_max[65535] = 'Z';
    assert(clutch::path_ref_set(p_max, max_arena, exact_max[..]));
    assert(clutch::path_ref_len(p_max) == 65536);
    assert(clutch::path_ref_view(p_max, max_arena) == exact_max[..]);

    // Reject embedded NUL in both inline and spill lengths without mutating dst or arena.
    var nul_inline: u8[5] = ['a', 'b', 0, 'c', 'd'];
    assert(!clutch::path_ref_set(p, arena, nul_inline[..]));
    assert(arena.spill_bytes.len == saved_spill_len);
    assert(clutch::path_ref_view(p, arena) == buf600[..]);

    var nul_long: u8[>..] = [];
    fill_repeat(nul_long, 'f', 300);
    nul_long[280] = 0;
    assert(!clutch::path_ref_set(p, arena, nul_long[..]));
    assert(arena.spill_bytes.len == saved_spill_len);
    assert(clutch::path_ref_view(p, arena) == buf600[..]);

    // path_ref_copy across arenas, same-arena, self-copy, and path_overflow_copy / reset / clear.
    var dst_arena = clutch::PathOverflowArena { .. };
    var copied_p = clutch::PathRef { .. };
    assert(clutch::path_ref_copy(copied_p, dst_arena, p, arena));
    assert(clutch::path_ref_view(copied_p, dst_arena) == buf600[..]);

    var same_arena_p = clutch::PathRef { .. };
    assert(clutch::path_ref_copy(same_arena_p, arena, p, arena));
    assert(clutch::path_ref_view(same_arena_p, arena) == buf600[..]);
    assert(clutch::path_ref_copy(p, arena, p, arena));
    assert(clutch::path_ref_view(p, arena) == buf600[..]);

    var cloned_arena = clutch::PathOverflowArena { .. };
    clutch::path_overflow_copy(cloned_arena, arena);
    assert(clutch::path_ref_view(p257, cloned_arena) == buf257[..]);
    assert(clutch::path_ref_view(p, cloned_arena) == buf600[..]);

    clutch::path_ref_clear(p);
    assert(p.src_kind == clutch::PATH_SRC_INLINE);
    assert(clutch::path_ref_len(p) == 0);
    assert(clutch::path_ref_view(p, arena) == "");

    clutch::path_overflow_reset(arena);
    assert(arena.spill_bytes.len == 0);
}

fn test_config_path_spill_copy_and_long_start_dir() {
    var seg400: u8[>..] = [];
    for i in 400 {
        if i == 0 {
            seg400.push('/');
        } else if i == 200 {
            seg400.push('/');
        } else {
            seg400.push('p');
        }
    }

    var cc400: u8[>..] = [];
    cc400.append(seg400[..]);
    cc400.append("/clang");

    var entry400: u8[>..] = [];
    entry400.append(seg400[..]);
    entry400.append("/entry.goose");

    var out_dir400: u8[>..] = [];
    out_dir400.append(seg400[..]);
    out_dir400.append("/out");

    var out_dll400: u8[>..] = [];
    out_dll400.append(seg400[..]);
    out_dll400.append("/lib.dll");

    var out_hdr400: u8[>..] = [];
    out_hdr400.append(seg400[..]);
    out_hdr400.append("/lib.h");

    var watch_b400: u8[>..] = [];
    watch_b400.append(seg400[..]);
    watch_b400.append("/watch_b");

    var toml: u8[>..] = [];
    toml.append("[toolchain]\ncc = \"");
    toml.append(cc400[..]);
    toml.append("\"\n\n[[dll]]\nname = \"long_mod\"\nentry = \"");
    toml.append(entry400[..]);
    toml.append("\"\nout_dir = \"");
    toml.append(out_dir400[..]);
    toml.append("\"\nout_dll = \"");
    toml.append(out_dll400[..]);
    toml.append("\"\nout_header = \"");
    toml.append(out_hdr400[..]);
    toml.append("\"\nwatch_dirs = [\"");
    toml.append(entry400[..]);
    toml.append("\", \"");
    toml.append(watch_b400[..]);
    toml.append("\"]\n");

    var cfg = clutch::ClutchConfig { .. };
    assert(clutch::parse_config_toml(toml[..], cfg));
    assert(clutch::cfg_cc(cfg) == cc400[..]);
    assert(cfg.dlls.len == 1);

    let d .= cfg.dlls[0];
    assert(clutch::dll_entry(cfg, d) == entry400[..]);
    assert(clutch::dll_out_dir(cfg, d) == out_dir400[..]);
    assert(clutch::dll_out_dll(cfg, d) == out_dll400[..]);
    assert(clutch::dll_out_header(cfg, d) == out_hdr400[..]);

    var expected_watch: u8[>..] = [];
    expected_watch.append(entry400[..]);
    expected_watch.push('\n');
    expected_watch.append(watch_b400[..]);
    assert(clutch::dll_watch_dirs(cfg, d) == expected_watch[..]);

    // CLUTCH_CACHE_DIR with > 400 bytes spills cleanly, and > 65536 fails without mutating.
    assert(clutch::apply_env_kv("CLUTCH_CACHE_DIR", out_dir400[..], cfg));
    assert(clutch::cfg_cache_dir(cfg) == out_dir400[..]);

    var too_long_cache: u8[>..] = [];
    fill_repeat(too_long_cache, 'q', 65537);
    assert(!clutch::apply_env_kv("CLUTCH_CACHE_DIR", too_long_cache[..], cfg));
    assert(clutch::cfg_cache_dir(cfg) == out_dir400[..]);

    // copy_config preserves all spilled paths independently of source mutations.
    var cloned = clutch::ClutchConfig { .. };
    clutch::copy_config(cfg, cloned);
    assert(clutch::parse_config_toml("[build]\nmax_shard_mb = 2\n", cfg));
    assert(cfg.dlls.len == 0);
    assert(clutch::cfg_cc(cfg) == "auto");
    assert(clutch::cfg_cache_dir(cfg) == "");

    assert(clutch::cfg_cc(cloned) == cc400[..]);
    assert(clutch::cfg_cache_dir(cloned) == out_dir400[..]);
    assert(cloned.dlls.len == 1);
    let cd .= cloned.dlls[0];
    assert(clutch::dll_entry(cloned, cd) == entry400[..]);
    assert(clutch::dll_out_dir(cloned, cd) == out_dir400[..]);
    assert(clutch::dll_out_dll(cloned, cd) == out_dll400[..]);
    assert(clutch::dll_out_header(cloned, cd) == out_hdr400[..]);
    assert(clutch::dll_watch_dirs(cloned, cd) == expected_watch[..]);

    // load_config handles > 300-byte and > 1100-byte start_dir paths without truncation.
    make_dir("build");
    make_dir("build/tmp_long_cfg_test");
    assert(write_file("build/tmp_long_cfg_test/clutch.toml", "[build]\nmax_shard_mb = 32\n"));

    var deep_start: u8[>..] = [];
    deep_start.append("build/tmp_long_cfg_test");
    for _ in 16 {
        deep_start.push('/');
        for _ in 70 {
            deep_start.push('d');
        }
    }
    assert(deep_start.len > 1100);

    var walked_cfg = clutch::ClutchConfig { .. };
    assert(clutch::load_config(deep_start[..], walked_cfg));
    assert(walked_cfg.max_shard_mb == 32);

    delete_file("build/tmp_long_cfg_test/clutch.toml");
    delete_dir("build/tmp_long_cfg_test");
}

fn test_config_cache_prune_bounds_and_copy() {
    var cfg = clutch::ClutchConfig { .. };
    assert(cfg.cache_max_gb == 4);
    assert(cfg.cache_max_days == 14);

    assert(clutch::parse_config_toml("[build]\ncache_max_gb = 8\ncache_max_days = 30\n", cfg));
    assert(cfg.cache_max_gb == 8);
    assert(cfg.cache_max_days == 30);

    var cloned = clutch::ClutchConfig { .. };
    clutch::copy_config(cfg, cloned);
    assert(cloned.cache_max_gb == 8);
    assert(cloned.cache_max_days == 30);

    assert(clutch::apply_env_kv("CLUTCH_CACHE_MAX_GB", "0", cfg));
    assert(clutch::apply_env_kv("CLUTCH_CACHE_MAX_DAYS", "0", cfg));
    assert(cfg.cache_max_gb == 0);
    assert(cfg.cache_max_days == 0);
    assert(!clutch::apply_env_kv("CLUTCH_CACHE_MAX_GB", "-1", cfg));
}

fn test_config_frontend_and_c_units() {
    var cfg = clutch::ClutchConfig { .. };
    assert(clutch::cfg_frontend(cfg) == "goose");
    assert(cfg.c_units == 0);

    assert(clutch::parse_config_toml(
        "[build]\nc_units = 8\n[toolchain]\nfrontend = \"goosew\"\n",
        cfg,
    ));
    assert(cfg.c_units == 8);
    assert(clutch::cfg_frontend(cfg) == "goosew");

    var cloned = clutch::ClutchConfig { .. };
    clutch::copy_config(cfg, cloned);
    assert(cloned.c_units == 8);
    assert(clutch::cfg_frontend(cloned) == "goosew");

    assert(clutch::apply_env_kv("CLUTCH_FRONTEND", "auto", cfg));
    assert(clutch::apply_env_kv("CLUTCH_C_UNITS", "12", cfg));
    assert(clutch::cfg_frontend(cfg) == "auto");
    assert(cfg.c_units == 12);
    assert(!clutch::apply_env_kv("CLUTCH_C_UNITS", "-1", cfg));
    assert(!clutch::apply_env_kv("CLUTCH_FRONTEND", "", cfg));
}

fn main() {
    test_bytes_helpers();
    test_sha256_nist_vectors();
    test_config_defaults_and_empty();
    test_config_parse_and_profile_match();
    test_config_multiline_and_literal_strings();
    test_config_load_upward_and_env();
    test_config_reuse_and_rollback();
    test_config_invalid_toml();
    test_path_ref_inline_spill_and_guards();
    test_config_path_spill_copy_and_long_start_dir();
    test_config_cache_prune_bounds_and_copy();
    test_config_frontend_and_c_units();
    print("core_test: ok\n");
}
