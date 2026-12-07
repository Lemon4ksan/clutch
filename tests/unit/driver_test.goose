// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Unit tests for driver/argv.goose, driver/toolchain.goose, driver/cache.goose, driver/linker.goose.
//
// RUN: goose build -o %t.exe %s
// RUN: %t.exe
import std;
import os;
import cli from "../..";

fn test_parse_cc_and_msvc_argv() {
    var cc_args: (const u8[:])[>..] = [];
    cc_args.push("-O2");
    cc_args.push("-mno-avx");
    cc_args.push("main.c");
    cc_args.push("rt.o");
    cc_args.push("-o");
    cc_args.push("app.exe");
    cc_args.push("@pkg.rsp");
    cc_args.push("-Wl,--stack,33554432");
    cc_args.push("-lm");

    var p = clutch_cli::ParsedCCArgs { .. };
    clutch_cli::parse_cc_argv(cc_args[..], clutch_cli::STYLE_CC, p);
    assert(p.style == clutch_cli::STYLE_CC);
    assert(!p.is_version_probe && !p.compile_only && !p.is_shared && !p.debug_flag);
    assert(p.opt_level[..] == "O2");
    assert(p.c_inputs.len == 1 && clutch::path_ref_view(p.c_inputs[0], p.path_arena) == "main.c");
    assert(p.obj_inputs.len == 1 && clutch::path_ref_view(p.obj_inputs[0], p.path_arena) == "rt.o");
    assert(p.rsp_inputs.len == 1 && clutch::path_ref_view(p.rsp_inputs[0], p.path_arena) == "pkg.rsp");
    assert(clutch::path_ref_view(p.out_path, p.path_arena) == "app.exe");
    assert(p.compile_flags.len == 1 && clutch::path_ref_view(p.compile_flags[0], p.path_arena) == "-mno-avx");
    assert(p.link_flags.len == 2);

    var ms_args: (const u8[:])[>..] = [];
    ms_args.push("/nologo");
    ms_args.push("/O2");
    ms_args.push("/LD");
    ms_args.push("/Fe:foo.dll");
    ms_args.push("/Fo:build\\");
    ms_args.push("main.c");
    ms_args.push("rt.obj");
    ms_args.push("@pkg.rsp");
    ms_args.push("/STACK:33554432");

    var pm = clutch_cli::ParsedCCArgs { .. };
    clutch_cli::parse_cc_argv(ms_args[..], clutch_cli::STYLE_MSVC, pm);
    assert(pm.style == clutch_cli::STYLE_MSVC);
    assert(pm.is_shared);
    assert(pm.opt_level[..] == "O2");
    assert(clutch::path_ref_view(pm.out_path, pm.path_arena) == "foo.dll");
    assert(clutch::path_ref_view(pm.fo_dir, pm.path_arena) == "build\\");
    assert(pm.link_flags.len == 1 && clutch::path_ref_view(pm.link_flags[0], pm.path_arena) == "/STACK:33554432");
    for i in pm.compile_flags.len {
        let cf = clutch::path_ref_view(pm.compile_flags[i], pm.path_arena);
        assert(cf != "/STACK:33554432");
    }
}

fn test_rsp_quoting_windows_paths_with_spaces() {
    var cc_q: u8[>..] = [];
    clutch_cli::format_rsp_path("C:\\Program Files\\My Dir\\a.o", clutch_cli::STYLE_CC, cc_q);
    assert(cc_q[..] == "\"C:\\\\Program Files\\\\My Dir\\\\a.o\"");

    var ms_q: u8[>..] = [];
    clutch_cli::format_rsp_path("C:\\Program Files\\My Dir\\", clutch_cli::STYLE_MSVC, ms_q);
    assert(ms_q[..] == "\"C:\\Program Files\\My Dir\\\\\"");

    var plain: u8[>..] = [];
    clutch_cli::format_rsp_path("build/a.o", clutch_cli::STYLE_CC, plain);
    assert(plain[..] == "build/a.o");
}

fn test_cache_ignores_partial_tmp_and_publishes_atomically() {
    var root: u8[>..] = [];
    root.append("build/tmp_drv_cache_");
    clutch::append_i64(root, clutch_sys::pid());
    let _ = clutch_sys::remove_tree(root[..]);
    assert(clutch_sys::mkdir_p(root[..]));

    var key: u8[>..] = [];
    clutch_cli::compute_shard_cache_key("gcc-1", "-O2", "aaaa", "bbbb", key);
    assert(key.len == 64);

    // Place stale .tmp. file -> cache_lookup must ignore it.
    var sub: u8[>..] = [];
    sub.append(root[..]);
    sub.append("/cache/");
    sub.append(key[..2]);
    assert(clutch_sys::mkdir_p(sub[..]));
    var bogus: u8[>..] = [];
    bogus.append(sub[..]);
    bogus.push('/');
    bogus.append(key[..]);
    bogus.append(".tmp.999.o");
    assert(write_file(bogus[..], "partial"));

    var out_obj: u8[>..] = [];
    var out_meta = clutch_cli::ShardMeta { .. };
    assert(!clutch_cli::cache_lookup(root[..], key[..], clutch_cli::STYLE_CC, out_obj, out_meta));

    // Publish real temp object -> atomic publish -> lookup hits with metadata.
    var src_obj: u8[>..] = [];
    src_obj.append(root[..]);
    src_obj.append("/fresh.o");
    assert(write_file(src_obj[..], "ELF_DUMMY_PAYLOAD_123456"));

    var meta = clutch_cli::ShardMeta {
        c_bytes:      1234,
        fn_count:     7,
        compile_ms:   42,
        peak_rss_kb:  81920,
        obj_bytes:    24,
        text_bytes:   512,
        rodata_bytes: 128,
        data_bytes:   64,
        ..
    };
    clutch::set_bounded(meta.ns, "kiln");
    clutch::set_bounded(meta.shard, "kiln_00");

    var pub_obj: u8[>..] = [];
    assert(clutch_cli::cache_publish(root[..], key[..], clutch_cli::STYLE_CC, src_obj[..], meta, pub_obj));
    assert(clutch_cli::cache_lookup(root[..], key[..], clutch_cli::STYLE_CC, out_obj, out_meta));
    assert(out_obj[..] == pub_obj[..]);
    assert(out_meta.cache_hit);
    assert(out_meta.text_bytes == 512 && out_meta.peak_rss_kb == 81920 && out_meta.ns[..] == "kiln");

    // Prune with max_bytes = 1 removes stale tmp and cached entries.
    var rem_cnt: i64 = 0;
    var freed_b: i64 = 0;
    clutch_cli::cache_prune(root[..], 1, 0, rem_cnt, freed_b);
    assert(rem_cnt >= 2 && freed_b > 0);
    let _ = clutch_sys::remove_tree(root[..]);
}

fn test_toolchain_skips_self_and_distinct_abi_shims() {
    var gh: u8[>..] = [];
    gh.append("build/tmp_tc_home_");
    clutch::append_i64(gh, clutch_sys::pid());
    let _ = clutch_sys::remove_tree(gh[..]);
    assert(clutch_sys::mkdir_p(gh[..]));

    var self_p: u8[>..] = [];
    let _ = clutch_sys::self_exe(self_p);

    // Explicit path pointing to self must be refused (Review Focus #1).
    var tc = clutch_cli::ResolvedToolchain { .. };
    var err: u8[>..] = [];
    assert(!clutch_cli::resolve_toolchain(self_p[..], gh[..], self_p[..], tc, err));
    assert(clutch::index_of(err[..], "recursive") >= 0);

    // Auto discovery resolves a real compiler whose path != self_p and not under shims/.
    assert(clutch_cli::resolve_toolchain("auto", gh[..], self_p[..], tc, err));
    let real_cc = clutch::path_ref_view(tc.cc_path, tc.path_arena);
    assert(real_cc.len > 0 && real_cc != self_p[..]);
    let shim_cc = clutch::path_ref_view(tc.shim_cc_path, tc.path_arena);
    assert(clutch::index_of(shim_cc, "/clutch/shims/") >= 0);

    let _ = clutch_sys::remove_tree(gh[..]);
}

fn test_build_sidecar_parser_and_auto_prune() {
    // 1. `.build` parser handles comments, lists, scalars, platform suffixes, and cmake_target.
    let bf_src = """
        // sidecar comment
        /* block comment */
        c_sources = ["a.c", "sub/b.c"];
        c_sources_windows = "win.c";
        c_include = ["inc"];
        c_defines = ["FOO=1", "BAR=\"ok\""];
        c_flags_cc_linux = ["-Wall"];
        c_flags_msvc = ["/W3"];
        c_libs_macos = ["z"];
        cmake_target = "ext_tgt";
    """;
    var bundle = clutch_cli::ExportNativeBundle { .. };
    clutch_cli::parse_build_sidecar_text(bf_src, bundle);
    assert(clutch_cli::bundle_has_item(bundle.items[..], bundle.arena, clutch_cli::EXP_SCOPE_ALL, clutch_cli::EXP_KIND_SRC, "a.c"));
    assert(clutch_cli::bundle_has_item(bundle.items[..], bundle.arena, clutch_cli::EXP_SCOPE_ALL, clutch_cli::EXP_KIND_SRC, "sub/b.c"));
    assert(clutch_cli::bundle_has_item(bundle.items[..], bundle.arena, clutch_cli::EXP_SCOPE_WIN, clutch_cli::EXP_KIND_SRC, "win.c"));
    assert(clutch_cli::bundle_has_item(bundle.items[..], bundle.arena, clutch_cli::EXP_SCOPE_ALL, clutch_cli::EXP_KIND_INC_DIR, "inc"));
    assert(clutch_cli::bundle_has_item(bundle.items[..], bundle.arena, clutch_cli::EXP_SCOPE_ALL, clutch_cli::EXP_KIND_DEF, "FOO=1"));
    assert(clutch_cli::bundle_has_item(bundle.items[..], bundle.arena, clutch_cli::EXP_SCOPE_LINUX, clutch_cli::EXP_KIND_FLG_CC, "-Wall"));
    assert(clutch_cli::bundle_has_item(bundle.items[..], bundle.arena, clutch_cli::EXP_SCOPE_ALL, clutch_cli::EXP_KIND_FLG_MSVC, "/W3"));
    assert(clutch_cli::bundle_has_item(bundle.items[..], bundle.arena, clutch_cli::EXP_SCOPE_MACOS, clutch_cli::EXP_KIND_LIB, "z"));
    assert(clutch_cli::bundle_has_item(bundle.items[..], bundle.arena, clutch_cli::EXP_SCOPE_ALL, clutch_cli::EXP_KIND_TODO, "cmake_target=ext_tgt"));

    // 2. maybe_auto_prune skips when (0, 0), stamps & removes stale tmp files when enabled, and throttles repeats.
    var p_root: u8[>..] = [];
    p_root.append("build/tmp_autoprune_");
    clutch::append_i64(p_root, clutch_sys::pid());
    let _ = clutch_sys::remove_tree(p_root[..]);
    assert(clutch_sys::mkdir_p(p_root[..]));

    clutch_cli::maybe_auto_prune(p_root[..], p_root[..], 0, 0);
    var stamp_p: u8[>..] = [];
    stamp_p.append(p_root[..]);
    stamp_p.append("/.last_prune");
    assert(!file_exists(stamp_p[..]));

    var stale_sub: u8[>..] = [];
    stale_sub.append(p_root[..]);
    stale_sub.append("/cache/ab");
    assert(clutch_sys::mkdir_p(stale_sub[..]));
    stale_sub.append("/deadbeef.tmp.1.o");
    assert(write_file(stale_sub[..], "partial"));

    clutch_cli::maybe_auto_prune(p_root[..], p_root[..], 4, 14);
    assert(file_exists(stamp_p[..]));
    assert(!file_exists(stale_sub[..]));

    // Second immediate call is throttled by `.last_prune` so newly created .tmp. survives.
    assert(write_file(stale_sub[..], "partial2"));
    clutch_cli::maybe_auto_prune(p_root[..], p_root[..], 4, 14);
    assert(file_exists(stale_sub[..]));

    let _ = clutch_sys::remove_tree(p_root[..]);

    // 3. Flag table & sanitizer error checks.
    assert(clutch_cli::goose_flag_takes_value("--color"));
    assert(clutch_cli::goose_flag_takes_value("--stdlib"));
    assert(clutch_cli::build_flag_takes_value("--stack-reserve"));

    // 4. Target name sanitization for `clutch export`.
    var tgt: u8[>..] = [];
    clutch_cli::sanitize_export_target_name("my app", tgt);
    assert(tgt[..] == "my_app");
    clutch_cli::sanitize_export_target_name("-bad.name", tgt);
    assert(tgt[..] == "_-bad_name");
    clutch_cli::sanitize_export_target_name("", tgt);
    assert(tgt[..] == "app");
    clutch_cli::sanitize_export_target_name("shared_lib", tgt);
    assert(tgt[..] == "shared_lib");
}

fn test_cache_rejects_and_heals_corrupt_entries() {
    var root: u8[>..] = [];
    root.append("build/tmp_cache_corrupt_");
    clutch::append_i64(root, clutch_sys::pid());
    let _ = clutch_sys::remove_tree(root[..]);
    assert(clutch_sys::mkdir_p(root[..]));

    var key: u8[>..] = [];
    clutch_cli::compute_shard_cache_key("gcc-1", "-O2", "aaaa", "cccc", key);
    var dir:  u8[>..] = [];
    var obj:  u8[>..] = [];
    var meta: u8[>..] = [];
    assert(clutch_cli::build_cache_entry_paths(root[..], key[..], clutch_cli::STYLE_CC, dir, obj, meta));

    var src_obj: u8[>..] = [];
    src_obj.append(root[..]);
    src_obj.append("/seed.o");
    var m = clutch_cli::ShardMeta { obj_bytes: 24, .. };
    var out_obj: u8[>..] = [];
    var out_meta = clutch_cli::ShardMeta { .. };

    // (a) Truncated .o -> lookup returns false and cleans up both files.
    assert(write_file(src_obj[..], "ELF_DUMMY_PAYLOAD_123456"));
    var pub_obj: u8[>..] = [];
    assert(clutch_cli::cache_publish(root[..], key[..], clutch_cli::STYLE_CC, src_obj[..], m, pub_obj));
    assert(write_file(obj[..], "SHORT"));
    assert(!clutch_cli::cache_lookup(root[..], key[..], clutch_cli::STYLE_CC, out_obj, out_meta));
    assert(!file_exists(obj[..]) && !file_exists(meta[..]));

    // (b) 0-byte .o -> lookup returns false and self-heals.
    assert(write_file(src_obj[..], "ELF_DUMMY_PAYLOAD_123456"));
    assert(clutch_cli::cache_publish(root[..], key[..], clutch_cli::STYLE_CC, src_obj[..], m, pub_obj));
    assert(write_file(obj[..], ""));
    assert(!clutch_cli::cache_lookup(root[..], key[..], clutch_cli::STYLE_CC, out_obj, out_meta));
    assert(!file_exists(obj[..]) && !file_exists(meta[..]));

    // (c) Corrupt .meta -> lookup returns false and self-heals.
    assert(write_file(src_obj[..], "ELF_DUMMY_PAYLOAD_123456"));
    assert(clutch_cli::cache_publish(root[..], key[..], clutch_cli::STYLE_CC, src_obj[..], m, pub_obj));
    assert(write_file(meta[..], "{corrupt meta"));
    assert(!clutch_cli::cache_lookup(root[..], key[..], clutch_cli::STYLE_CC, out_obj, out_meta));
    assert(!file_exists(obj[..]) && !file_exists(meta[..]));

    // (d) Missing .meta -> lookup returns false and deletes orphan .o.
    assert(write_file(src_obj[..], "ELF_DUMMY_PAYLOAD_123456"));
    assert(clutch_cli::cache_publish(root[..], key[..], clutch_cli::STYLE_CC, src_obj[..], m, pub_obj));
    assert(delete_file(meta[..]));
    assert(!clutch_cli::cache_lookup(root[..], key[..], clutch_cli::STYLE_CC, out_obj, out_meta));
    assert(!file_exists(obj[..]));

    // Clean republish after healing succeeds.
    assert(write_file(src_obj[..], "ELF_DUMMY_PAYLOAD_123456"));
    assert(clutch_cli::cache_publish(root[..], key[..], clutch_cli::STYLE_CC, src_obj[..], m, pub_obj));
    assert(clutch_cli::cache_lookup(root[..], key[..], clutch_cli::STYLE_CC, out_obj, out_meta));
    assert(out_meta.obj_bytes == 24 && out_meta.cache_hit);

    let _ = clutch_sys::remove_tree(root[..]);
}

fn main() {
    test_parse_cc_and_msvc_argv();
    test_rsp_quoting_windows_paths_with_spaces();
    test_cache_ignores_partial_tmp_and_publishes_atomically();
    test_cache_rejects_and_heals_corrupt_entries();
    test_toolchain_skips_self_and_distinct_abi_shims();
    test_build_sidecar_parser_and_auto_prune();
    print("driver_test: ok\n");
}
